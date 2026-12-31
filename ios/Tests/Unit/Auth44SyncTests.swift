import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

final class Auth44SyncTests: XCTestCase {
    private func makeDatabase(_ prefix: String) throws -> LocalDatabase {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("auth44-sync-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return try LocalDatabase(path: dir.appendingPathComponent("store.sqlite").path)
    }

    private func makeProfile(id: UUID, owner: Auth3Owner) -> LocalProfile {
        LocalProfile(
            id: id,
            createdAt: Phase1BFixture.now,
            onboardingCompletedAt: Phase1BFixture.now,
            productNoticeVersion: "v1",
            productNoticeSeenAt: Phase1BFixture.now,
            ownership: .accountLinked,
            accountUserID: owner.subject,
            accountLinkState: .linked
        )
    }

    private func makeSettings(profileID: UUID) -> AppSettings {
        AppSettings(
            profileID: profileID,
            preferredGroundingAssetID: nil,
            preferredModality: .silent,
            hapticsEnabled: false,
            lastSelectedHistoryPeriod: .sevenDays,
            diagnosticsEnabled: false,
            updatedAt: Phase1BFixture.now,
            revision: 1
        )
    }

    private func seedAccount(
        _ database: LocalDatabase,
        owner: Auth3Owner,
        profileID: UUID = Phase1BFixture.profileID,
        checkInID: UUID = Phase1BFixture.entityID,
        operationID: UUID = Phase1BFixture.operationID,
        idempotencyKey: UUID = Phase1BFixture.key
    ) async throws {
        try await database.createProfile(
            makeProfile(id: profileID, owner: owner),
            settings: makeSettings(profileID: profileID)
        )
        let checkIn = SubmittedCheckIn(
            id: checkInID,
            profileID: profileID,
            reportedForLocalDate: "2026-07-27",
            reportedTimezoneID: "Asia/Calcutta",
            occurrence: .yes,
            perceivedIntensity: nil,
            presentState: .fineNow,
            spcOutcome: .calmer,
            postEpisodeSupport: .calmingAudio,
            sleepHelpOutcome: nil,
            note: owner == .alpha ? "alpha-note" : "beta-note",
            createdAt: Phase1BFixture.now,
            updatedAt: Phase1BFixture.now,
            revision: 1,
            deletedAt: nil
        )
        try await database.submitCheckIn(checkIn, draftID: nil)
        try await database.enqueue(SynchronizationOperation(
            id: operationID,
            profileID: profileID,
            entityType: .checkIn,
            entityID: checkInID,
            operation: .upsert,
            idempotencyKey: idempotencyKey,
            baseRevision: 0,
            localRevision: 1,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: Phase1BFixture.now,
            updatedAt: Phase1BFixture.now
        ))
    }

    private struct ClientHandle {
        let client: SupabaseClient
        let storage: Auth01InMemoryAuthStorage
        let key: String
    }

    private func makeClient(owner: Auth3Owner, marker: String, host: String, expiresAt: Date) throws -> ClientHandle {
        let key = UUID().uuidString
        let (client, storage) = makeAuth01IsolatedClient(storageKey: key, host: host)
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: storage,
            storageKey: key,
            userID: owner.subject,
            provider: .google,
            accessMarker: marker,
            refreshMarker: owner == .alpha ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: expiresAt
        ))
        return ClientHandle(client: client, storage: storage, key: key)
    }

    @MainActor
    func testPauseBeforeSealRetainsPendingEditsAndBlocksBFromSendingA() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let host = UUID().uuidString.lowercased() + ".invalid"
        let ledger = Auth44ReceiptLedger()
        let baseNow = Date(timeIntervalSince1970: rig.slots.now)
        let expiry = baseNow.addingTimeInterval(3600)
        let handleA = try makeClient(
            owner: .alpha, marker: Auth01Markers.accessA, host: host, expiresAt: expiry
        )
        let clientA = handleA.client
        defer { try? handleA.storage.remove(key: handleA.key) }
        let handleB = try makeClient(
            owner: .beta, marker: Auth01Markers.accessB, host: host, expiresAt: expiry
        )
        let clientB = handleB.client
        defer { try? handleB.storage.remove(key: handleB.key) }
        await ledger.register(accessMarker: Auth01Markers.accessA, owner: Auth3Owner.alpha.subject)
        await ledger.register(accessMarker: Auth01Markers.accessB, owner: Auth3Owner.beta.subject)

        let dbA = try makeDatabase("alpha")
        let dbB = try makeDatabase("beta")
        let keyOpA = UUID()
        try await seedAccount(dbA, owner: .alpha, idempotencyKey: keyOpA)
        try await seedAccount(dbB, owner: .beta, idempotencyKey: UUID())

        try rig.flow.publish(rig.first, session: XCTUnwrap(clientA.auth.currentSession))
        let ticketA = try XCTUnwrap(rig.flow.worker)
        let ownerA = try Auth42Owner(XCTUnwrap(rig.flow.presentedIntent))
        let sync = Auth44SyncCoordinator(now: { baseNow })
        let tokenA = sync.open(
            owner: ownerA,
            credentialGeneration: UUID(),
            ticket: ticketA,
            expiresAt: expiry
        )

        // Pause A before sealing; pending edit must stay unsent in A's DB.
        sync.pauseBeforeSeal(owner: ownerA)
        let pausedRetry = await sync.runNext(Auth44SyncInvocation(
            token: tokenA,
            flow: rig.flow,
            database: dbA,
            profileID: Phase1BFixture.profileID,
            authenticatedUserID: Auth3Owner.alpha.subject,
            client: clientA,
            host: host,
            ledger: ledger
        ))
        if case .success = pausedRetry {
            XCTFail("Paused outgoing owner must not dispatch")
        }
        try rig.flow.close()
        try rig.flow.publish(rig.second, session: XCTUnwrap(clientB.auth.currentSession))
        let ticketB = try XCTUnwrap(rig.flow.worker)
        let ownerB = try Auth42Owner(XCTUnwrap(rig.flow.presentedIntent))
        let tokenB = sync.open(
            owner: ownerB,
            credentialGeneration: UUID(),
            ticket: ticketB,
            expiresAt: expiry
        )

        // Attempt to send A's payload under B's token/credentials: blocked with zero wire hits.
        let crossOwner = await sync.runNext(Auth44SyncInvocation(
            token: tokenA,
            flow: rig.flow,
            database: dbA,
            profileID: Phase1BFixture.profileID,
            authenticatedUserID: Auth3Owner.alpha.subject,
            client: clientB,
            host: host,
            ledger: ledger
        ))
        if case .success = crossOwner {
            XCTFail("Stale A token must never dispatch under B")
        }
        let opsAfterCross = try await dbA.operations(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(opsAfterCross.first?.state, .pending)
        let appliedUnderB = await ledger.appliedCount(owner: Auth3Owner.alpha.subject, idempotencyKey: keyOpA)
        XCTAssertEqual(appliedUnderB, 0)
        let wrongCreds = await ledger.wrongCredentialCount
        XCTAssertEqual(wrongCreds, 0)

        // B syncs its own edit cleanly.
        let betaResult = await sync.runNext(Auth44SyncInvocation(
            token: tokenB,
            flow: rig.flow,
            database: dbB,
            profileID: Phase1BFixture.profileID,
            authenticatedUserID: Auth3Owner.beta.subject,
            client: clientB,
            host: host,
            ledger: ledger
        ))
        XCTAssertEqual(try betaResult.get(), true)

        // Return to A with fresh generation + credential generation; original idempotency key applies once.
        sync.pauseBeforeSeal(owner: ownerB)
        try rig.flow.close()
        try rig.flow.publish(rig.first, session: XCTUnwrap(clientA.auth.currentSession))
        let ticketA2 = try XCTUnwrap(rig.flow.worker)
        let ownerA2 = try Auth42Owner(XCTUnwrap(rig.flow.presentedIntent))
        XCTAssertNotEqual(ownerA2.generation, ownerA.generation)
        let tokenA2 = sync.open(
            owner: ownerA2,
            credentialGeneration: UUID(),
            ticket: ticketA2,
            expiresAt: expiry
        )
        let resumed = await sync.runNext(Auth44SyncInvocation(
            token: tokenA2,
            flow: rig.flow,
            database: dbA,
            profileID: Phase1BFixture.profileID,
            authenticatedUserID: Auth3Owner.alpha.subject,
            client: clientA,
            host: host,
            ledger: ledger
        ))
        XCTAssertEqual(try resumed.get(), true)
        let appliedAfterReturn = await ledger.appliedCount(owner: Auth3Owner.alpha.subject, idempotencyKey: keyOpA)
        XCTAssertEqual(appliedAfterReturn, 1)
        let finalOpsA = try await dbA.operations(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(finalOpsA.first?.state, .synced)
        XCTAssertEqual(finalOpsA.first?.idempotencyKey, keyOpA)
        let obs = await ledger.observations
        XCTAssertTrue(obs.allSatisfy(\.bearerMatchedPayloadOwner))
    }

    @MainActor
    func testLateSuccessAndLateFailureAfterSwitchSettleNothingForBOrA() async throws {
        for dropReply in [false, true] {
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            let host = UUID().uuidString.lowercased() + ".invalid"
            let ledger = Auth44ReceiptLedger()
            await ledger.setDropNextReply(dropReply)
            let baseNow = Date(timeIntervalSince1970: rig.slots.now)
            let expiry = baseNow.addingTimeInterval(3600)
            let handleA = try makeClient(
                owner: .alpha, marker: Auth01Markers.accessA, host: host, expiresAt: expiry
            )
            let clientA = handleA.client
            defer { try? handleA.storage.remove(key: handleA.key) }
            let handleB = try makeClient(
                owner: .beta, marker: Auth01Markers.accessB, host: host, expiresAt: expiry
            )
            let clientB = handleB.client
            defer { try? handleB.storage.remove(key: handleB.key) }
            await ledger.register(accessMarker: Auth01Markers.accessA, owner: Auth3Owner.alpha.subject)
            await ledger.register(accessMarker: Auth01Markers.accessB, owner: Auth3Owner.beta.subject)

            let dbA = try makeDatabase("late-a-\(dropReply)")
            let dbB = try makeDatabase("late-b-\(dropReply)")
            let keyOpA = UUID()
            try await seedAccount(dbA, owner: .alpha, idempotencyKey: keyOpA)
            try await seedAccount(dbB, owner: .beta, idempotencyKey: UUID())

            try rig.flow.publish(rig.first, session: XCTUnwrap(clientA.auth.currentSession))
            let ticketA = try XCTUnwrap(rig.flow.worker)
            let ownerA = try Auth42Owner(XCTUnwrap(rig.flow.presentedIntent))
            let sync = Auth44SyncCoordinator(now: { baseNow })
            let tokenA = sync.open(
                owner: ownerA,
                credentialGeneration: UUID(),
                ticket: ticketA,
                expiresAt: expiry
            )

            let afterSendGate = Auth34SDKGate()
            defer { afterSendGate.release() }
            let inflight = Task {
                await sync.runNext(Auth44SyncInvocation(
                    token: tokenA,
                    flow: rig.flow,
                    database: dbA,
                    profileID: Phase1BFixture.profileID,
                    authenticatedUserID: Auth3Owner.alpha.subject,
                    client: clientA,
                    host: host,
                    ledger: ledger,
                    gates: dropReply ? RemoteMutationRPCGates(didRespond: {
                        try? await afterSendGate.park()
                    }) : .none,
                    afterSendGate: dropReply ? nil : afterSendGate
                ))
            }
            try await afterSendGate.waitForEntry()

            // Installation lock MUST NOT be held across network suspension:
            // closing A, publishing B, and syncing B all proceed immediately.
            sync.pauseBeforeSeal(owner: ownerA)
            try rig.flow.close()
            try rig.flow.publish(rig.second, session: XCTUnwrap(clientB.auth.currentSession))
            let ticketB = try XCTUnwrap(rig.flow.worker)
            let ownerB = try Auth42Owner(XCTUnwrap(rig.flow.presentedIntent))
            let tokenB = sync.open(
                owner: ownerB,
                credentialGeneration: UUID(),
                ticket: ticketB,
                expiresAt: expiry
            )
            let betaResult = await sync.runNext(Auth44SyncInvocation(
                token: tokenB,
                flow: rig.flow,
                database: dbB,
                profileID: Phase1BFixture.profileID,
                authenticatedUserID: Auth3Owner.beta.subject,
                client: clientB,
                host: host,
                ledger: ledger
            ))
            XCTAssertEqual(try betaResult.get(), true)

            afterSendGate.release()
            let lateOutcome = await inflight.value
            if case .success = lateOutcome {
                XCTFail("Stale response after A->B switch must not settle")
            }

            // B remains synced; A's local row was not marked synced or lost.
            let betaOps = try await dbB.operations(profileID: Phase1BFixture.profileID)
            XCTAssertEqual(betaOps.first?.state, .synced)
            let alphaRevBefore = try await dbA.entityRevision(
                profileID: Phase1BFixture.profileID,
                entityType: .checkIn,
                entityID: Phase1BFixture.entityID
            )
            XCTAssertNil(alphaRevBefore?.acknowledgedRemoteRevision)

            // Returning A recovers interrupted row and replays same idempotency key with ZERO duplicates.
            sync.pauseBeforeSeal(owner: ownerB)
            try rig.flow.close()
            try rig.flow.publish(rig.first, session: XCTUnwrap(clientA.auth.currentSession))
            let ticketA2 = try XCTUnwrap(rig.flow.worker)
            let ownerA2 = try Auth42Owner(XCTUnwrap(rig.flow.presentedIntent))
            let tokenA2 = sync.open(
                owner: ownerA2,
                credentialGeneration: UUID(),
                ticket: ticketA2,
                expiresAt: expiry
            )
            if var stranded = try await dbA.operations(profileID: Phase1BFixture.profileID).first,
               stranded.state == .syncing
            {
                stranded.state = .pending
                try await dbA.saveOperation(stranded)
            }
            let retryA = await sync.runNext(Auth44SyncInvocation(
                token: tokenA2,
                flow: rig.flow,
                database: dbA,
                profileID: Phase1BFixture.profileID,
                authenticatedUserID: Auth3Owner.alpha.subject,
                client: clientA,
                host: host,
                ledger: ledger
            ))
            XCTAssertEqual(try retryA.get(), true)
            let appliedCount = await ledger.appliedCount(owner: Auth3Owner.alpha.subject, idempotencyKey: keyOpA)
            XCTAssertEqual(appliedCount, 1)
            let finalA = try await dbA.operations(profileID: Phase1BFixture.profileID)
            XCTAssertEqual(finalA.first?.state, .synced)
        }
    }

    @MainActor
    func testExpiredCredentialsAndCredentialRotationBlockDispatchAndAck() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let host = UUID().uuidString.lowercased() + ".invalid"
        let ledger = Auth44ReceiptLedger()
        let baseNow = Date(timeIntervalSince1970: rig.slots.now)
        let expiry = baseNow.addingTimeInterval(60)
        let handleA = try makeClient(
            owner: .alpha, marker: Auth01Markers.accessA, host: host, expiresAt: expiry
        )
        let clientA = handleA.client
        defer { try? handleA.storage.remove(key: handleA.key) }
        await ledger.register(accessMarker: Auth01Markers.accessA, owner: Auth3Owner.alpha.subject)

        let dbA = try makeDatabase("expired")
        let keyOpA = UUID()
        try await seedAccount(dbA, owner: .alpha, idempotencyKey: keyOpA)

        try rig.flow.publish(rig.first, session: XCTUnwrap(clientA.auth.currentSession))
        let ticketA = try XCTUnwrap(rig.flow.worker)
        let ownerA = try Auth42Owner(XCTUnwrap(rig.flow.presentedIntent))
        let sync = Auth44SyncCoordinator(now: { baseNow.addingTimeInterval(120) })
        let expiredToken = sync.open(
            owner: ownerA,
            credentialGeneration: UUID(),
            ticket: ticketA,
            expiresAt: expiry
        )
        let expiredResult = await sync.runNext(Auth44SyncInvocation(
            token: expiredToken,
            flow: rig.flow,
            database: dbA,
            profileID: Phase1BFixture.profileID,
            authenticatedUserID: Auth3Owner.alpha.subject,
            client: clientA,
            host: host,
            ledger: ledger
        ))
        if case .success = expiredResult {
            XCTFail("Expired credentials must not dispatch")
        }
        let obsCount = await ledger.observations.count
        XCTAssertEqual(obsCount, 0)
        let opsAfterExpired = try await dbA.operations(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(opsAfterExpired.first?.state, .pending)

        // Credential generation rotation mid-flight blocks acknowledgment.
        sync.setClock { baseNow }
        let gen1 = sync.open(owner: ownerA, credentialGeneration: UUID(), ticket: ticketA, expiresAt: expiry)
        let gate = Auth34SDKGate()
        defer { gate.release() }
        let inflight = Task {
            await sync.runNext(Auth44SyncInvocation(
                token: gen1,
                flow: rig.flow,
                database: dbA,
                profileID: Phase1BFixture.profileID,
                authenticatedUserID: Auth3Owner.alpha.subject,
                client: clientA,
                host: host,
                ledger: ledger,
                afterSendGate: gate
            ))
        }
        try await gate.waitForEntry()
        _ = sync.open(owner: ownerA, credentialGeneration: UUID(), ticket: ticketA, expiresAt: expiry)
        gate.release()
        let rotatedResult = await inflight.value
        if case .success = rotatedResult {
            XCTFail("Rotated credential generation must reject stale ack")
        }
        XCTAssertEqual(sync.staleAcknowledgements, 1)
    }

    @MainActor
    func testOfflineLaunchLostConnectivityAndEmptyLocalStoreAgainstRemoteOwner() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let host = UUID().uuidString.lowercased() + ".invalid"
        let ledger = Auth44ReceiptLedger()
        let baseNow = Date(timeIntervalSince1970: rig.slots.now)
        let expiry = baseNow.addingTimeInterval(3600)
        let handleA = try makeClient(
            owner: .alpha, marker: Auth01Markers.accessA, host: host, expiresAt: expiry
        )
        let clientA = handleA.client
        defer { try? handleA.storage.remove(key: handleA.key) }
        await ledger.register(accessMarker: Auth01Markers.accessA, owner: Auth3Owner.alpha.subject)

        try rig.flow.publish(rig.first, session: XCTUnwrap(clientA.auth.currentSession))
        let ticketA = try XCTUnwrap(rig.flow.worker)
        let ownerA = try Auth42Owner(XCTUnwrap(rig.flow.presentedIntent))
        let sync = Auth44SyncCoordinator(now: { baseNow })
        let tokenA = sync.open(owner: ownerA, credentialGeneration: UUID(), ticket: ticketA, expiresAt: expiry)

        // 1. Offline launch: zero sends, edit retained.
        let dbOffline = try makeDatabase("offline")
        let keyOp = UUID()
        try await seedAccount(dbOffline, owner: .alpha, idempotencyKey: keyOp)
        let offlineLaunch = await sync.runNext(Auth44SyncInvocation(
            token: tokenA,
            flow: rig.flow,
            database: dbOffline,
            profileID: Phase1BFixture.profileID,
            authenticatedUserID: Auth3Owner.alpha.subject,
            client: clientA,
            host: host,
            ledger: ledger,
            offline: true
        ))
        if case .success = offlineLaunch {
            XCTFail("Offline launch must not dispatch")
        }
        let offlineOps = try await dbOffline.operations(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(offlineOps.first?.state, .pending)

        // 2. Lost connectivity: becomes failedRecoverable (.network), reconnect sends same idempotency key once.
        await ledger.setOffline(true)
        let lostResult = await sync.runNext(Auth44SyncInvocation(
            token: tokenA,
            flow: rig.flow,
            database: dbOffline,
            profileID: Phase1BFixture.profileID,
            authenticatedUserID: Auth3Owner.alpha.subject,
            client: clientA,
            host: host,
            ledger: ledger
        ))
        XCTAssertEqual(try lostResult.get(), true)
        let afterLoss = try await dbOffline.operations(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(afterLoss.first?.state, .failedRecoverable)
        XCTAssertEqual(afterLoss.first?.lastErrorCategory, .network)
        XCTAssertEqual(afterLoss.first?.idempotencyKey, keyOp)

        await ledger.setOffline(false)
        sync.setClock { baseNow.addingTimeInterval(60) }
        let reconnect = await sync.runNext(Auth44SyncInvocation(
            token: tokenA,
            flow: rig.flow,
            database: dbOffline,
            profileID: Phase1BFixture.profileID,
            authenticatedUserID: Auth3Owner.alpha.subject,
            client: clientA,
            host: host,
            ledger: ledger
        ))
        XCTAssertEqual(try reconnect.get(), true)
        let finalOfflineOps = try await dbOffline.operations(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(finalOfflineOps.first?.state, .synced)
        let appliedOnce = await ledger.appliedCount(owner: Auth3Owner.alpha.subject, idempotencyKey: keyOp)
        XCTAssertEqual(appliedOnce, 1)

        // 3. Existing remote owner (rev 3) with empty local store (rev 1): conflict, no overwrite.
        let dbEmpty = try makeDatabase("empty-remote")
        let emptyStoreProfile = UUID()
        let emptyStoreOp = UUID()
        let emptySettingsKey = UUID()
        try await dbEmpty.createProfile(
            makeProfile(id: emptyStoreProfile, owner: .alpha),
            settings: makeSettings(profileID: emptyStoreProfile)
        )
        try await dbEmpty.enqueue(SynchronizationOperation(
            id: emptyStoreOp,
            profileID: emptyStoreProfile,
            entityType: .settings,
            entityID: emptyStoreProfile,
            operation: .upsert,
            idempotencyKey: emptySettingsKey,
            baseRevision: 0,
            localRevision: 1,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: Phase1BFixture.now,
            updatedAt: Phase1BFixture.now
        ))
        await ledger.seedRevision(
            owner: Auth3Owner.alpha.subject,
            entityType: "settings",
            entityID: emptyStoreProfile,
            revision: 3
        )
        let emptyResult = await sync.runNext(Auth44SyncInvocation(
            token: tokenA,
            flow: rig.flow,
            database: dbEmpty,
            profileID: emptyStoreProfile,
            authenticatedUserID: Auth3Owner.alpha.subject,
            client: clientA,
            host: host,
            ledger: ledger
        ))
        XCTAssertEqual(try emptyResult.get(), true)
        let remoteRevAfter = await ledger.remoteRevision(
            owner: Auth3Owner.alpha.subject,
            entityType: "settings",
            entityID: emptyStoreProfile
        )
        XCTAssertEqual(remoteRevAfter, 3)
        let emptyOps = try await dbEmpty.operations(profileID: emptyStoreProfile)
        XCTAssertEqual(emptyOps.first?.state, .conflicted)
        XCTAssertEqual(emptyOps.first?.lastErrorCategory, .conflict)
    }

    @MainActor
    func testTombstoneAndConflictRulesUnchangedAcrossReturn() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let host = UUID().uuidString.lowercased() + ".invalid"
        let ledger = Auth44ReceiptLedger()
        let baseNow = Date(timeIntervalSince1970: rig.slots.now)
        let expiry = baseNow.addingTimeInterval(3600)
        let handleA = try makeClient(
            owner: .alpha, marker: Auth01Markers.accessA, host: host, expiresAt: expiry
        )
        let clientA = handleA.client
        defer { try? handleA.storage.remove(key: handleA.key) }
        await ledger.register(accessMarker: Auth01Markers.accessA, owner: Auth3Owner.alpha.subject)

        let db = try makeDatabase("tombstone")
        let keyCreate = UUID()
        try await seedAccount(db, owner: .alpha, idempotencyKey: keyCreate)
        let tombstoneID = UUID()
        let deleteOpKey = UUID()
        try await db.deleteCheckIn(DeleteCheckInRequest(
            id: Phase1BFixture.entityID,
            profileID: Phase1BFixture.profileID,
            date: Phase1BFixture.now,
            tombstoneID: tombstoneID,
            operationID: UUID(),
            idempotencyKey: deleteOpKey
        ))

        try rig.flow.publish(rig.first, session: XCTUnwrap(clientA.auth.currentSession))
        let ticket = try XCTUnwrap(rig.flow.worker)
        let owner = try Auth42Owner(XCTUnwrap(rig.flow.presentedIntent))
        let sync = Auth44SyncCoordinator(now: { baseNow })
        let token = sync.open(owner: owner, credentialGeneration: UUID(), ticket: ticket, expiresAt: expiry)

        // First drain the upsert (or conflict/tombstone path) and tombstone delete.
        for _ in 0 ..< 2 {
            _ = await sync.runNext(Auth44SyncInvocation(
                token: token,
                flow: rig.flow,
                database: db,
                profileID: Phase1BFixture.profileID,
                authenticatedUserID: Auth3Owner.alpha.subject,
                client: clientA,
                host: host,
                ledger: ledger
            ))
        }
        let tombstoned = await ledger.isTombstoned(
            owner: Auth3Owner.alpha.subject,
            entityType: "tombstone",
            entityID: tombstoneID
        )
        XCTAssertTrue(tombstoned)
        let storedTombstone = try await db.tombstone(id: tombstoneID, profileID: Phase1BFixture.profileID)
        XCTAssertNotNil(storedTombstone?.acknowledgedAt)
        XCTAssertNotNil(storedTombstone?.purgeAfter)

        let resolver = EntityConflictResolver()
        XCTAssertEqual(
            resolver.resolve(
                entityType: .tombstone,
                sameStableID: true,
                sameContent: false,
                deleteBaseIncludesEdit: true
            ),
            .delete
        )
        XCTAssertEqual(
            resolver.resolve(
                entityType: .tombstone,
                sameStableID: true,
                sameContent: false,
                deleteBaseIncludesEdit: false
            ),
            .requiresChoice([.keepRemoteRevision, .keepDelete])
        )
    }

    func testIntegratedPhase1StorePausePreventsStaleLoopFromWriting() async throws {
        let gateway = Auth44GatedGateway()
        let location = LocalStoreLocation(namespace: "auth44-store-\(UUID().uuidString)")
        let store = IntegratedPhase1Store(
            location: location,
            protection: NoOpProtectedFileApplicator(),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        let session = Phase1BFixture.session()
        let snapshot = try await store.resume(session: session)
        await gateway.waitForFirstCall()
        await store.pauseBackgroundSync()
        await gateway.release()
        // Allow cancelled loop to settle without mutating after fence bump.
        try await Task.sleep(for: .milliseconds(50))
        let countAfterPause = await gateway.callCount
        XCTAssertEqual(countAfterPause, 1)
        let saved = try await store.partnerContact(profileID: snapshot.profile.id)
        XCTAssertNil(saved)
    }
}

private actor Auth44GatedGateway: RemoteMutationGateway {
    private(set) var callCount = 0
    private var entryContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var entered = false
    private var released = false

    func waitForFirstCall() async {
        if entered {
            return
        }
        await withCheckedContinuation { entryContinuation = $0 }
    }

    func release() {
        released = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    func apply(_ request: RemoteMutationRequest) async throws -> RemoteMutationAcknowledgment {
        callCount += 1
        entered = true
        entryContinuation?.resume()
        entryContinuation = nil
        if !released {
            await withCheckedContinuation { releaseContinuation = $0 }
        }
        return RemoteMutationAcknowledgment(
            idempotencyKey: request.operation.idempotencyKey,
            entityID: request.operation.entityID,
            acceptedRevision: request.operation.localRevision,
            serverMutationID: UUID(),
            acknowledgedAt: nil,
            purgeAfter: nil
        )
    }
}

private nonisolated struct NoOpProtectedFileApplicator: ProtectedFileApplying {
    func applyProtection(to _: URL, kind _: ProtectedFileKind) throws {}
}
