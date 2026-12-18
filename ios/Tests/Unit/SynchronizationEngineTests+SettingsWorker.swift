import Foundation
import GRDB
@testable import SleepParalysisCompanion
import Supabase
import XCTest

extension SynchronizationEngineTests {
    func testB52B4ABeforeSnapshotCurrentRevisionCanBeSent() async throws {
        let path = temporaryDatabasePath()
        let database = try LocalDatabase(path: path)
        var profile = Phase1BFixture.profile()
        profile.ownership = .accountLinked
        profile.accountUserID = Phase1BFixture.userID
        profile.accountLinkState = .linked
        var settings = Phase1BFixture.settings()
        settings.revision = 2
        try await database.createProfile(profile, settings: settings)
        let operation = SynchronizationOperation(
            id: UUID(),
            profileID: profile.id,
            entityType: .settings,
            entityID: profile.id,
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: 1,
            localRevision: 2,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: Phase1BFixture.now,
            updatedAt: Phase1BFixture.now
        )
        try await database.enqueueLatestUpsert(operation)
        _ = try await claimInterruptedSettings(database, profileID: profile.id, now: Phase1BFixture.now)
        let reopened = try LocalDatabase(path: path)
        let gateway = ScriptedRemoteMutationGateway(.acknowledge)
        let engine = SynchronizationEngine(
            database: reopened,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: reopened),
            remote: gateway,
            clock: FixedClock(value: Phase1BFixture.now),
            random: FixedUnitRandom(value: 0)
        )
        let worked = try await engine.synchronizeNext(profileID: profile.id, authenticatedUserID: Phase1BFixture.userID)
        let operations = try await reopened.operations(profileID: profile.id)
        let calls = await gateway.callCount
        XCTAssertTrue(worked)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(operations.first?.id, operation.id)
        XCTAssertEqual(operations.first?.state, .synced)
    }

    func testB52B4AStartupReplaysReceiptAndAdvancesSuccessor() async throws {
        let location = LocalStoreLocation(namespace: "b52b4a-\(UUID().uuidString)")
        let session = AuthenticationSessionMaterial(
            userID: Phase1BFixture.userID,
            provider: .apple,
            accessToken: "fixture",
            refreshToken: "fixture",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let initialStore = IntegratedPhase1Store(
            location: location,
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain())
        )
        let initial = try await initialStore.resume(session: session)
        let database = try LocalDatabase(path: location.databaseURL().path)
        try await database.pool.write { db in
            try db.execute(
                sql: "UPDATE sync_operations SET state = 'deleted' WHERE profileID = ?",
                arguments: [initial.profile.id.uuidString]
            )
        }
        for entityType in [SyncEntityType.profile, .settings] {
            try await database.saveEntityRevision(EntityRevision(
                profileID: initial.profile.id,
                entityType: entityType,
                entityID: initial.profile.id,
                localRevision: 1,
                acknowledgedRemoteRevision: 1,
                lastRemoteMutationID: nil
            ))
        }
        var second = initial.settings
        second.revision = 2
        second.hapticsEnabled.toggle()
        try await database.saveSettings(second)
        func operation(_ revision: Int64) -> SynchronizationOperation {
            SynchronizationOperation(
                id: UUID(),
                profileID: initial.profile.id,
                entityType: .settings,
                entityID: initial.profile.id,
                operation: .upsert,
                idempotencyKey: UUID(),
                baseRevision: revision - 1,
                localRevision: revision,
                state: .pending,
                attemptCount: 0,
                nextAttemptAt: nil,
                lastErrorCategory: nil,
                createdAt: Phase1BFixture.now.addingTimeInterval(Double(revision)),
                updatedAt: Phase1BFixture.now
            )
        }
        let original = operation(2)
        try await database.enqueueLatestUpsert(original)
        let claimedValue = try await claimInterruptedSettings(database, profileID: initial.profile.id, now: Date())
        let claimed = try XCTUnwrap(claimedValue)
        let provider = LocalDatabaseOutboundPayloadProvider(database: database)
        guard case let .settings(dto) = try await provider.payload(for: claimed, authenticatedUserID: session.userID)
        else { return XCTFail("Expected settings") }
        let payload = try await database.settingsRequestSnapshot(
            operation: claimed,
            owner: session.userID,
            payload: dto
        )
        let gateway = LostSettingsReplyGateway()
        do {
            _ = try await gateway.apply(RemoteMutationRequest(
                operation: payload.0,
                authenticatedUserID: session.userID,
                payload: .settings(payload.1)
            ))
            XCTFail("Expected a lost reply")
        } catch RemoteMutationError.network {}
        var latest = second
        latest.revision = 3
        latest.defaultSleepSupport = .longSleepAid
        let successor = operation(3)
        try await database.savePartnerCallPreferences(
            latest,
            contact: nil,
            userID: session.userID,
            operation: successor
        )
        let restarted = IntegratedPhase1Store(
            location: location,
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        _ = try await restarted.resume(session: session)
        for _ in 0 ..< 500 {
            let operations = try await database.operations(profileID: initial.profile.id)
            if operations.first(where: { $0.id == successor.id })?.state == .synced {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let operations = try await database.operations(profileID: initial.profile.id)
        XCTAssertEqual(operations.first(where: { $0.id == original.id })?.state, .synced)
        XCTAssertEqual(operations.first(where: { $0.id == successor.id })?.state, .synced)
        let requests = await gateway.requests
        let replayCount = await gateway.replayCount
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(replayCount, 1)
        XCTAssertEqual(requests.last?.operation.id, successor.id)
        let persisted = try await database.settings(profileID: initial.profile.id)
        XCTAssertEqual(persisted, latest)
    }

    func testB52B4ALiveSettingsWorkerCannotBeRecoveredBySecondHandle() async throws {
        let path = temporaryDatabasePath()
        let first = try LocalDatabase(path: path)
        let second = try LocalDatabase(path: path)
        var profile = Phase1BFixture.profile()
        profile.ownership = .accountLinked
        profile.accountUserID = Phase1BFixture.userID
        profile.accountLinkState = .linked
        var settings = Phase1BFixture.settings()
        settings.revision = 2
        try await first.createProfile(profile, settings: settings)
        let operation = SynchronizationOperation(
            id: UUID(),
            profileID: profile.id,
            entityType: .settings,
            entityID: profile.id,
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: 1,
            localRevision: 2,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: Phase1BFixture.now,
            updatedAt: Phase1BFixture.now
        )
        try await first.enqueueLatestUpsert(operation)
        let gateway = GatedSettingsGateway()
        let engine1 = SynchronizationEngine(
            database: first,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: first),
            remote: gateway,
            clock: FixedClock(value: Phase1BFixture.now),
            random: FixedUnitRandom(value: 0)
        )
        let engine2 = SynchronizationEngine(
            database: second,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: second),
            remote: gateway,
            clock: FixedClock(value: Phase1BFixture.now),
            random: FixedUnitRandom(value: 0)
        )
        let profileID = profile.id
        let userID = Phase1BFixture.userID
        let worker = Task { try await engine1.synchronizeNext(profileID: profileID, authenticatedUserID: userID) }
        for _ in 0 ..< 200 {
            if await !gateway.requests.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let before = try await second.operations(profileID: profile.id)
        let beforeRequests = await gateway.requests
        XCTAssertEqual(beforeRequests.count, 1)
        XCTAssertEqual(before.first?.state, .syncing)
        let competed = try await engine2.synchronizeNext(
            profileID: profile.id,
            authenticatedUserID: Phase1BFixture.userID
        )
        let after = try await second.operations(profileID: profile.id)
        let afterRequests = await gateway.requests
        XCTAssertFalse(competed)
        XCTAssertEqual(after.first?.state, .syncing)
        XCTAssertEqual(after.first?.attemptCount, before.first?.attemptCount)
        XCTAssertEqual(afterRequests.count, 1)
        await gateway.release()
        let workerCompleted = try await worker.value
        XCTAssertTrue(workerCompleted)
        let final = try await second.operations(profileID: profile.id)
        XCTAssertEqual(final.first?.state, .synced)
    }

    func testB52B4BIndependentWorkProgressesDuringEitherDelivery() async throws {
        for (blocked, recoverSettings) in [(SyncEntityType.settings, false), (.checkIn, false), (.checkIn, true)] {
            let path = temporaryDatabasePath()
            let first = try LocalDatabase(path: path)
            let second = try LocalDatabase(path: path)
            var profile = Phase1BFixture.profile()
            profile.ownership = .accountLinked
            profile.accountUserID = Phase1BFixture.userID
            profile.accountLinkState = .linked
            var settings = Phase1BFixture.settings()
            settings.revision = 2
            try await first.createProfile(profile, settings: settings)
            let earlier = Phase1BFixture.now.addingTimeInterval(-1)
            let settingsOp = SynchronizationOperation(
                id: UUID(),
                profileID: profile.id,
                entityType: .settings,
                entityID: profile.id,
                operation: .upsert,
                idempotencyKey: UUID(),
                baseRevision: 1,
                localRevision: 2,
                state: .pending,
                attemptCount: 0,
                nextAttemptAt: nil,
                lastErrorCategory: nil,
                createdAt: blocked == .settings ? earlier : Phase1BFixture.now,
                updatedAt: Phase1BFixture.now
            )
            let otherOp = SynchronizationOperation(
                id: UUID(),
                profileID: profile.id,
                entityType: .checkIn,
                entityID: UUID(),
                operation: .upsert,
                idempotencyKey: UUID(),
                baseRevision: 0,
                localRevision: 1,
                state: .pending,
                attemptCount: 0,
                nextAttemptAt: nil,
                lastErrorCategory: nil,
                createdAt: blocked == .checkIn ? earlier : Phase1BFixture.now,
                updatedAt: Phase1BFixture.now
            )
            try await first.enqueue(settingsOp)
            try await first.enqueue(otherOp)
            let gateway = SelectivelyGatedGateway(blocked: blocked)
            let engine1 = SynchronizationEngine(
                database: first,
                payloadProvider: MixedPayloadProvider(database: first),
                remote: gateway,
                clock: FixedClock(value: Phase1BFixture.now),
                random: FixedUnitRandom(value: 0)
            )
            let engine2 = SynchronizationEngine(
                database: second,
                payloadProvider: MixedPayloadProvider(database: second),
                remote: gateway,
                clock: FixedClock(value: Phase1BFixture.now),
                random: FixedUnitRandom(value: 0)
            )
            let profileID = profile.id
            let worker = Task { try await engine1.synchronizeNext(
                profileID: profileID,
                authenticatedUserID: Phase1BFixture.userID
            ) }
            for _ in 0 ..< 200 {
                if await !gateway.requests.isEmpty {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            if recoverSettings {
                let interrupted = try await claimInterruptedSettings(
                    second,
                    profileID: profileID,
                    now: Phase1BFixture.now
                )
                XCTAssertEqual(interrupted?.id, settingsOp.id)
            }
            let before = try await second.operations(profileID: profileID)
            let didWork = try await engine2.synchronizeNext(
                profileID: profileID,
                authenticatedUserID: Phase1BFixture.userID
            )
            let after = try await second.operations(profileID: profileID)
            let requests = await gateway.requests
            let blockedID = blocked == .settings ? settingsOp.id : otherOp.id
            let otherID = blocked == .settings ? otherOp.id : settingsOp.id
            let otherState = after.first { $0.id == otherID }?.state.rawValue ?? "missing"
            print(
                "B52B4B blocked=\(blocked.rawValue) recover=\(recoverSettings) competitor=\(didWork) "
                    + "gateway=\(requests.map(\.operation.entityType.rawValue)) other=\(otherState)"
            )
            XCTAssertEqual(requests.first?.operation.id, blockedID)
            XCTAssertEqual(before.first { $0.id == blockedID }?.state, .syncing)
            XCTAssertEqual(after.first { $0.id == blockedID }?.state, .syncing)
            XCTAssertEqual(
                after.first { $0.id == blockedID }?.attemptCount,
                before.first { $0.id == blockedID }?.attemptCount
            )
            XCTAssertTrue(didWork)
            XCTAssertEqual(requests.map(\.operation.id), [blockedID, otherID])
            XCTAssertEqual(after.first { $0.id == otherID }?.state, .synced)
            await gateway.release()
            _ = try await worker.value
        }
    }

    func testB52B4InterruptedClaimsAfterReopen() async throws {
        for hasSnapshot in [true, false] {
            let path = temporaryDatabasePath()
            let database = try LocalDatabase(path: path)
            var profile = Phase1BFixture.profile()
            profile.ownership = .accountLinked
            profile.accountUserID = Phase1BFixture.userID
            profile.accountLinkState = .linked
            let initial = Phase1BFixture.settings()
            try await database.createProfile(profile, settings: initial)
            try await database.saveEntityRevision(EntityRevision(
                profileID: profile.id,
                entityType: .settings,
                entityID: profile.id,
                localRevision: 1,
                acknowledgedRemoteRevision: 1,
                lastRemoteMutationID: nil
            ))
            var second = initial
            second.revision = 2
            second.hapticsEnabled.toggle()
            try await database.saveSettings(second)
            func operation(_ revision: Int64) -> SynchronizationOperation {
                SynchronizationOperation(
                    id: UUID(),
                    profileID: profile.id,
                    entityType: .settings,
                    entityID: profile.id,
                    operation: .upsert,
                    idempotencyKey: UUID(),
                    baseRevision: revision - 1,
                    localRevision: revision,
                    state: .pending,
                    attemptCount: 0,
                    nextAttemptAt: nil,
                    lastErrorCategory: nil,
                    createdAt: Phase1BFixture.now.addingTimeInterval(Double(revision)),
                    updatedAt: Phase1BFixture.now
                )
            }
            let first = operation(2)
            try await database.enqueueLatestUpsert(first)
            let claimedValue = try await claimInterruptedSettings(
                database,
                profileID: profile.id,
                now: Phase1BFixture.now
            )
            let claimed = try XCTUnwrap(claimedValue)
            let gateway = LostSettingsReplyGateway()
            if hasSnapshot {
                let provider = LocalDatabaseOutboundPayloadProvider(database: database)
                guard case let .settings(dto) = try await provider.payload(
                    for: claimed,
                    authenticatedUserID: Phase1BFixture.userID
                ) else { return XCTFail("Expected settings") }
                let payload = try await database.settingsRequestSnapshot(
                    operation: claimed,
                    owner: Phase1BFixture.userID,
                    payload: dto
                )
                do {
                    _ = try await gateway.apply(RemoteMutationRequest(
                        operation: payload.0,
                        authenticatedUserID: Phase1BFixture.userID,
                        payload: .settings(payload.1)
                    ))
                    XCTFail("Expected lost reply")
                } catch RemoteMutationError.network {}
            }
            var third = second
            third.revision = 3
            third.defaultSleepSupport = .longSleepAid
            let successor = operation(3)
            try await database.savePartnerCallPreferences(
                third,
                contact: nil,
                userID: Phase1BFixture.userID,
                operation: successor
            )
            let reopened = try LocalDatabase(path: path)
            let engine = SynchronizationEngine(
                database: reopened,
                payloadProvider: LocalDatabaseOutboundPayloadProvider(database: reopened),
                remote: gateway,
                clock: FixedClock(value: Phase1BFixture.now),
                random: FixedUnitRandom(value: 0)
            )
            let advanced = try await engine.synchronizeNext(
                profileID: profile.id,
                authenticatedUserID: Phase1BFixture.userID
            )
            XCTAssertTrue(
                advanced,
                "Interrupted claim should enter replay or explicit conflict: snapshot=\(hasSnapshot)"
            )
            let state = try await reopened.operations(profileID: profile.id)
            XCTAssertEqual(state.first(where: { $0.id == first.id })?.state, hasSnapshot ? .synced : .conflicted)
            let persistedSettings = try await reopened.settings(profileID: profile.id)
            XCTAssertEqual(persistedSettings, third)
            if hasSnapshot {
                let successorAdvanced = try await engine.synchronizeNext(
                    profileID: profile.id,
                    authenticatedUserID: Phase1BFixture.userID
                )
                XCTAssertTrue(successorAdvanced)
                let requests = await gateway.requests
                XCTAssertEqual(requests.count, 3)
                XCTAssertEqual(requests.last?.operation.id, successor.id)
                let replayCount = await gateway.replayCount
                XCTAssertEqual(replayCount, 1)
            } else {
                XCTAssertEqual(state.first(where: { $0.id == successor.id })?.state, .pending)
                let requests = await gateway.requests
                XCTAssertEqual(requests.count, 0)
            }
        }
    }
}

private actor GatedSettingsGateway: RemoteMutationGateway {
    private(set) var requests: [RemoteMutationRequest] = []
    private var released = false

    func release() {
        released = true
    }

    func apply(_ request: RemoteMutationRequest) async throws -> RemoteMutationAcknowledgment {
        requests.append(request)
        for _ in 0 ..< 500 {
            if released {
                return RemoteMutationAcknowledgment(
                    idempotencyKey: request.operation.idempotencyKey,
                    entityID: request.operation.entityID,
                    acceptedRevision: request.operation.localRevision,
                    serverMutationID: UUID(),
                    acknowledgedAt: nil,
                    purgeAfter: nil
                )
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw RemoteMutationError.network
    }
}

private struct MixedPayloadProvider: OutboundPayloadProviding {
    let database: LocalDatabase
    func payload(
        for operation: SynchronizationOperation,
        authenticatedUserID: UUID
    ) async throws -> RemoteMutationPayload {
        if operation.entityType == .settings {
            return try await LocalDatabaseOutboundPayloadProvider(database: database).payload(
                for: operation,
                authenticatedUserID: authenticatedUserID
            )
        }
        return try await FixedPayloadProvider(ownerUserID: authenticatedUserID).payload(
            for: operation,
            authenticatedUserID: authenticatedUserID
        )
    }
}

private actor SelectivelyGatedGateway: RemoteMutationGateway {
    let blocked: SyncEntityType
    private(set) var requests: [RemoteMutationRequest] = []
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    init(blocked: SyncEntityType) {
        self.blocked = blocked
    }

    func release() {
        released = true; continuation?.resume(); continuation = nil
    }

    func apply(_ request: RemoteMutationRequest) async throws -> RemoteMutationAcknowledgment {
        requests.append(request)
        if request.operation.entityType == blocked, !released {
            await withCheckedContinuation { continuation = $0 }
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

actor LostSettingsReplyGateway {
    private(set) var requests: [RemoteMutationRequest] = []
    private var receipt: RemoteMutationAcknowledgment?
    private(set) var replayCount = 0
}

extension LostSettingsReplyGateway: RemoteMutationGateway {
    func apply(_ request: RemoteMutationRequest) async throws -> RemoteMutationAcknowledgment {
        requests.append(request)
        if let receipt, receipt.idempotencyKey == request.operation.idempotencyKey {
            guard let first = requests.first,
                  first.operation.id == request.operation.id,
                  first.operation.baseRevision == request.operation.baseRevision,
                  first.operation.localRevision == request.operation.localRevision,
                  case let .settings(firstPayload) = first.payload,
                  case let .settings(replayedPayload) = request.payload,
                  firstPayload == replayedPayload else { throw RemoteMutationError.validation }
            replayCount += 1
            return receipt
        }
        guard request.operation.baseRevision == (receipt == nil ? 1 : 2),
              request.operation.localRevision == request.operation.baseRevision + 1
        else {
            throw RemoteMutationError.validation
        }
        let acknowledgment = RemoteMutationAcknowledgment(
            idempotencyKey: request.operation.idempotencyKey,
            entityID: request.operation.entityID,
            acceptedRevision: request.operation.localRevision,
            serverMutationID: UUID(),
            acknowledgedAt: nil,
            purgeAfter: nil
        )
        if receipt == nil {
            receipt = acknowledgment
            throw RemoteMutationError.network
        }
        return acknowledgment
    }
}
