import Foundation
import GRDB
@testable import SleepParalysisCompanion
import Supabase
import XCTest

extension SynchronizationEngineTests {
    func testB52B3SubmittedSettingsReplaySurvivesNewerEditAndReopen() async throws {
        let path = temporaryDatabasePath()
        let database = try LocalDatabase(path: path)
        var profile = Phase1BFixture.profile()
        profile.ownership = .accountLinked
        profile.accountUserID = Phase1BFixture.userID
        profile.accountLinkState = .linked
        var initial = Phase1BFixture.settings()
        initial.preferredGroundingAssetID = "fictional-asset"
        initial.bedtimeRemindersEnabled = false
        try await database.createProfile(profile, settings: initial)
        try await database.saveEntityRevision(EntityRevision(
            profileID: profile.id,
            entityType: .settings,
            entityID: profile.id,
            localRevision: 1,
            acknowledgedRemoteRevision: 1,
            lastRemoteMutationID: nil
        ))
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
        var second = initial
        second.hapticsEnabled.toggle()
        second.revision = 2
        try await database.saveSettings(second)
        let firstOperation = operation(2)
        try await database.enqueueLatestUpsert(firstOperation)
        let gateway = LostSettingsReplyGateway()
        let engine = SynchronizationEngine(
            database: database,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: database),
            remote: gateway,
            clock: FixedClock(value: Phase1BFixture.now),
            random: FixedUnitRandom(value: 0)
        )
        _ = try await engine.synchronizeNext(profileID: profile.id, authenticatedUserID: Phase1BFixture.userID)
        // Emulate a v12 snapshot written before outbound revisions were separated.
        // Its original base/revision and idempotency identity must replay unchanged.
        try await database.pool.write { db in
            let data = try XCTUnwrap(Data.fetchOne(
                db,
                sql: "SELECT request FROM settings_outbound_requests WHERE operationID = ?",
                arguments: [firstOperation.id.uuidString]
            ))
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            object.removeValue(forKey: "outboundBaseRevision")
            try db.execute(
                sql: "UPDATE settings_outbound_requests SET request = ? WHERE operationID = ?",
                arguments: [JSONSerialization.data(withJSONObject: object), firstOperation.id.uuidString]
            )
        }
        var third = second
        third.defaultSleepSupport = .longSleepAid
        third.revision = 3
        let successor = operation(3)
        let contact = try XCTUnwrap(PartnerContact(name: "Alex Example", phoneNumber: "2025550199"))
        try await database.savePartnerCallPreferences(
            third,
            contact: contact,
            userID: Phase1BFixture.userID,
            operation: successor
        )
        let reopened = try LocalDatabase(path: path)
        let snapshot = try await reopened.pool.read { db in
            try Data.fetchOne(
                db,
                sql: "SELECT request FROM settings_outbound_requests WHERE operationID = ?",
                arguments: [firstOperation.id.uuidString]
            )
        }
        let snapshotText = try XCTUnwrap(String(bytes: XCTUnwrap(snapshot), encoding: .utf8))
        XCTAssertFalse(snapshotText.contains("2025550199"))
        XCTAssertFalse(snapshotText.contains("bedtimeRemindersEnabled"))
        let earlyEngine = SynchronizationEngine(
            database: reopened,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: reopened),
            remote: gateway,
            clock: FixedClock(value: Phase1BFixture.now),
            random: FixedUnitRandom(value: 0)
        )
        let earlyWork = try await earlyEngine.synchronizeNext(
            profileID: profile.id,
            authenticatedUserID: Phase1BFixture.userID
        )
        XCTAssertFalse(earlyWork)
        let retryEngine = SynchronizationEngine(
            database: reopened,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: reopened),
            remote: gateway,
            clock: FixedClock(value: Phase1BFixture.now.addingTimeInterval(120)),
            random: FixedUnitRandom(value: 0)
        )
        _ = try await retryEngine.synchronizeNext(profileID: profile.id, authenticatedUserID: Phase1BFixture.userID)
        let intermediateRevision = try await reopened.entityRevision(
            profileID: profile.id,
            entityType: .settings,
            entityID: profile.id
        )
        let intermediateSettings = try await reopened.settings(profileID: profile.id)
        XCTAssertEqual(intermediateRevision?.acknowledgedRemoteRevision, 2)
        XCTAssertEqual(intermediateSettings, third)
        _ = try await retryEngine.synchronizeNext(profileID: profile.id, authenticatedUserID: Phase1BFixture.userID)
        let requests = await gateway.requests
        XCTAssertEqual(requests.count, 3)
        guard requests.count == 3 else { return }
        XCTAssertEqual(requests[0].operation.id, requests[1].operation.id)
        XCTAssertEqual(requests[0].operation.idempotencyKey, requests[1].operation.idempotencyKey)
        XCTAssertEqual(requests[0].operation.baseRevision, requests[1].operation.baseRevision)
        XCTAssertEqual(requests[0].operation.localRevision, requests[1].operation.localRevision)
        guard case let .settings(firstPayload) = requests[0].payload,
              case let .settings(replayedPayload) = requests[1].payload
        else { return XCTFail("Expected settings payloads") }
        XCTAssertEqual(firstPayload, replayedPayload)
        let payloadData = try JSONEncoder().encode(firstPayload)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
        XCTAssertEqual(
            Set(json.keys),
            Set([
                "id",
                "owner_user_id",
                "preferred_grounding_asset_id",
                "preferred_modality",
                "haptics_enabled",
                "default_sleep_support",
                "default_post_episode_support",
                "revision",
            ])
        )
        let payloadText = try XCTUnwrap(String(bytes: payloadData, encoding: .utf8))
        XCTAssertFalse(payloadText.contains("2025550199"))
        XCTAssertEqual(requests[2].operation.id, successor.id)
        XCTAssertEqual(requests[2].operation.idempotencyKey, successor.idempotencyKey)
        XCTAssertNotEqual(requests[2].operation.idempotencyKey, requests[0].operation.idempotencyKey)
        let replayCount = await gateway.replayCount
        XCTAssertEqual(replayCount, 1)
        let saved = try await reopened.settings(profileID: profile.id)
        XCTAssertEqual(saved, third)
        let revision = try await reopened.entityRevision(
            profileID: profile.id,
            entityType: .settings,
            entityID: profile.id
        )
        XCTAssertEqual(revision?.acknowledgedRemoteRevision, 3)
    }

    func testB52B2SettingsRevisionGapAndAcknowledgedControl() async throws {
        for remoteInitialRevision: Int64 in [0, 1, 2, 3] {
            let acknowledged: Int64 = remoteInitialRevision == 3 ? 1 : remoteInitialRevision
            let path = temporaryDatabasePath()
            let database = try LocalDatabase(path: path)
            var profile = Phase1BFixture.profile()
            profile.ownership = .accountLinked
            profile.accountUserID = Phase1BFixture.userID
            profile.accountLinkState = .linked
            var initial = Phase1BFixture.settings()
            // The SQL allow-list requires this nullable key to be present; use a
            // fictional non-nil asset so synthesized Codable emits the key.
            initial.preferredGroundingAssetID = "fictional-asset"
            initial.bedtimeRemindersEnabled = false
            try await database.createProfile(profile, settings: initial)
            try await database.saveEntityRevision(EntityRevision(
                profileID: profile.id,
                entityType: .settings,
                entityID: profile.id,
                localRevision: 1,
                acknowledgedRemoteRevision: acknowledged,
                lastRemoteMutationID: nil
            ))
            var haptics = initial
            haptics.hapticsEnabled.toggle()
            haptics.revision = 2
            try await database.saveSettings(haptics)
            if remoteInitialRevision == 2 {
                try await database.saveEntityRevision(EntityRevision(
                    profileID: profile.id,
                    entityType: .settings,
                    entityID: profile.id,
                    localRevision: 2,
                    acknowledgedRemoteRevision: 2,
                    lastRemoteMutationID: nil
                ))
            }
            var latest = haptics
            latest.defaultSleepSupport = .longSleepAid
            latest.revision = 3
            let contact = try XCTUnwrap(PartnerContact(name: "Alex Example", phoneNumber: "2025550199"))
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
                    createdAt: Phase1BFixture.now,
                    updatedAt: Phase1BFixture.now
                )
            }
            let older = operation(2)
            let newer = operation(3)
            try await database.savePartnerCallPreferences(
                latest,
                contact: contact,
                userID: Phase1BFixture.userID,
                operation: newer
            )
            try await database.enqueueLatestUpsert(older)
            let before = try await database.operations(profileID: profile.id)
            XCTAssertEqual(before.count, 1)
            XCTAssertEqual(before.first?.id, newer.id)
            XCTAssertEqual(before.first?.state, .pending)

            let gateway = SettingsRevisionGateway(remoteRevision: remoteInitialRevision)
            let engine = SynchronizationEngine(
                database: database,
                payloadProvider: LocalDatabaseOutboundPayloadProvider(database: database),
                remote: gateway,
                clock: FixedClock(value: Phase1BFixture.now),
                random: FixedUnitRandom(value: 0)
            )
            let didWork = try await engine.synchronizeNext(
                profileID: profile.id,
                authenticatedUserID: Phase1BFixture.userID
            )
            let drained = try await engine.synchronizeNext(
                profileID: profile.id,
                authenticatedUserID: Phase1BFixture.userID
            )
            XCTAssertTrue(didWork)
            XCTAssertFalse(drained)
            let requests = await gateway.requests
            XCTAssertEqual(requests.count, 1)
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(request.operation.baseRevision, acknowledged)
            XCTAssertEqual(request.operation.localRevision, acknowledged + 1)
            let payloadData = try JSONEncoder().encode(request.payload)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
            XCTAssertEqual(
                Set(json.keys),
                Set([
                    "id",
                    "owner_user_id",
                    "preferred_grounding_asset_id",
                    "preferred_modality",
                    "haptics_enabled",
                    "default_sleep_support",
                    "default_post_episode_support",
                    "revision",
                ])
            )
            let payloadText = try XCTUnwrap(String(bytes: payloadData, encoding: .utf8))
            XCTAssertFalse(payloadText.contains("2025550199"))
            let reopened = try LocalDatabase(path: path)
            let snapshot = try await reopened.pool.read { db in
                try Data.fetchOne(
                    db,
                    sql: "SELECT request FROM settings_outbound_requests WHERE operationID = ?",
                    arguments: [newer.id.uuidString]
                )
            }
            let snapshotText = try XCTUnwrap(String(bytes: XCTUnwrap(snapshot), encoding: .utf8))
            XCTAssertFalse(snapshotText.contains("2025550199"))
            XCTAssertFalse(snapshotText.contains("bedtimeRemindersEnabled"))
            let stored = try await reopened.settings(profileID: profile.id)
            let storedContact = try await reopened.partnerContact(profileID: profile.id)
            let after = try await reopened.operations(profileID: profile.id)
            let revision = try await reopened.entityRevision(
                profileID: profile.id,
                entityType: .settings,
                entityID: profile.id
            )
            let remoteFinal = await gateway.remoteRevision
            XCTAssertEqual(stored, latest)
            XCTAssertEqual(storedContact, contact)
            XCTAssertEqual(after.count, 1)
            XCTAssertEqual(after.first?.id, newer.id)
            XCTAssertEqual(after.first?.idempotencyKey, newer.idempotencyKey)
            XCTAssertEqual(after.first?.attemptCount, 1)
            XCTAssertEqual(after.first?.state, remoteInitialRevision == 3 ? .conflicted : .synced)
            XCTAssertEqual(after.first?.lastErrorCategory, remoteInitialRevision == 3 ? .conflict : nil)
            XCTAssertEqual(remoteFinal, remoteInitialRevision == 3 ? 3 : acknowledged + 1)
            XCTAssertEqual(
                revision?.acknowledgedRemoteRevision,
                remoteInitialRevision == 3 ? acknowledged : acknowledged + 1
            )
            let completedOperation = try XCTUnwrap(after.first)
            let savedSettings = try XCTUnwrap(stored)
            print(
                "B52B2 remote-before=\(remoteInitialRevision) submitted-base=\(request.operation.baseRevision) "
                    + "submitted-revision=\(request.operation.localRevision) remote-after=\(remoteFinal) "
                    + "state=\(completedOperation.state.rawValue) "
                    + "error=\(completedOperation.lastErrorCategory?.rawValue ?? "none") "
                    + "attempts=\(completedOperation.attemptCount) local-revision=\(savedSettings.revision) "
                    + "contact=retained bedtime-reminders=\(savedSettings.bedtimeRemindersEnabled) "
                    + "payload-keys=\(json.keys.sorted().joined(separator: ","))"
            )
        }
    }
}

/// Models a typed revision compare-and-swap conflict at the engine boundary.
private actor SettingsRevisionGateway: RemoteMutationGateway {
    private(set) var remoteRevision: Int64
    private(set) var requests: [RemoteMutationRequest] = []

    init(remoteRevision: Int64) {
        self.remoteRevision = remoteRevision
    }

    func apply(_ request: RemoteMutationRequest) async throws -> RemoteMutationAcknowledgment {
        requests.append(request)
        guard case let .settings(dto) = request.payload,
              request.operation.entityType == .settings,
              request.operation.operation == .upsert,
              dto.id == request.operation.entityID,
              dto.ownerUserID == request.authenticatedUserID,
              dto.revision == request.operation.localRevision,
              request.operation.localRevision == request.operation.baseRevision + 1
        else { throw RemoteMutationError.validation }
        guard request.operation.baseRevision == remoteRevision else {
            throw RemoteMutationError.conflict(remoteRevision: remoteRevision)
        }
        remoteRevision = request.operation.localRevision
        return RemoteMutationAcknowledgment(
            idempotencyKey: request.operation.idempotencyKey,
            entityID: request.operation.entityID,
            acceptedRevision: remoteRevision,
            serverMutationID: UUID(),
            acknowledgedAt: nil,
            purgeAfter: nil
        )
    }
}
