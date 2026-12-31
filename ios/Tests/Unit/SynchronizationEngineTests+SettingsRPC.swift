import Foundation
import GRDB
@testable import SleepParalysisCompanion
import Supabase
import XCTest

extension SynchronizationEngineTests {
    func testB52B7SettingsConflictAtRPCBoundary() async throws {
        let fixture = try await enqueueB52B7SettingsEdit()
        let database = fixture.database
        let settings = fixture.settings
        let operation = fixture.operation
        let profileID = settings.profileID
        let watermark = EntityRevision(
            profileID: profileID,
            entityType: .settings,
            entityID: profileID,
            localRevision: 1,
            acknowledgedRemoteRevision: 1,
            lastRemoteMutationID: UUID()
        )
        try await database.saveEntityRevision(watermark)
        let executor = B52B7ErrorExecutor(.settingsRevisionConflict)
        let remote = SupabaseRemoteMutationGateway(
            executor: executor,
            identifier: FixedIdentifierGenerator(value: UUID())
        )
        let engine = SynchronizationEngine(
            database: database,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: database),
            remote: remote,
            clock: FixedClock(value: Phase1BFixture.now),
            random: FixedUnitRandom(value: 0)
        )
        let didWork = try await engine.synchronizeNext(profileID: profileID, authenticatedUserID: Phase1BFixture.userID)
        XCTAssertTrue(didWork)
        let operations = try await database.operations(profileID: profileID)
        let result = try XCTUnwrap(operations.first)
        XCTAssertEqual(result.id, operation.id)
        XCTAssertEqual(result.idempotencyKey, operation.idempotencyKey)
        XCTAssertEqual(result.state, .conflicted)
        XCTAssertEqual(result.lastErrorCategory, .conflict)
        XCTAssertEqual(result.attemptCount, 1)
        XCTAssertNil(result.nextAttemptAt)
        let requests = await executor.requests
        let sent = try XCTUnwrap(requests.first)
        XCTAssertEqual(sent.idempotencyKey, operation.idempotencyKey)
        XCTAssertEqual(sent.baseRevision, 1)
        XCTAssertEqual(sent.entityRevision, 2)
        let (issued, payload) = try await database.settingsRequestSnapshot(
            operation: result, owner: Phase1BFixture.userID, payload: nil
        )
        XCTAssertEqual(issued.idempotencyKey, sent.idempotencyKey)
        XCTAssertEqual(issued.baseRevision, sent.baseRevision)
        XCTAssertEqual(issued.localRevision, sent.entityRevision)
        guard case let .settings(sentPayload) = sent.payload else { return XCTFail("Expected settings upsert") }
        XCTAssertEqual(payload, sentPayload)
        let durableSettings = try await database.settings(profileID: profileID)
        XCTAssertEqual(durableSettings, settings)

        var edited = settings
        edited.revision += 1
        edited.hapticsEnabled.toggle()
        let successor = b52b7SettingsOperation(profileID: profileID, revision: edited.revision)
        try await database.savePartnerCallPreferences(
            edited, contact: nil, userID: Phase1BFixture.userID, operation: successor
        )
        let later = SynchronizationEngine(
            database: database,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: database),
            remote: remote,
            clock: FixedClock(value: Phase1BFixture.now.addingTimeInterval(120)),
            random: FixedUnitRandom(value: 0)
        )
        let moreWork = try await later.synchronizeNext(profileID: profileID, authenticatedUserID: Phase1BFixture.userID)
        XCTAssertFalse(moreWork)
        let remaining = try await database.operations(profileID: profileID)
        XCTAssertEqual(remaining.first(where: { $0.id == operation.id }), result)
        XCTAssertEqual(remaining.first(where: { $0.id == successor.id }), successor)
        let (_, retainedPayload) = try await database.settingsRequestSnapshot(
            operation: result, owner: Phase1BFixture.userID, payload: nil
        )
        XCTAssertEqual(retainedPayload, payload)
        let retainedSettings = try await database.settings(profileID: profileID)
        let retainedWatermark = try await database.entityRevision(
            profileID: profileID,
            entityType: .settings,
            entityID: profileID
        )
        let requestCount = await executor.requests.count
        XCTAssertEqual(retainedSettings, edited)
        XCTAssertEqual(retainedWatermark, watermark)
        XCTAssertEqual(requestCount, 1)
        print(
            "B52B7 revision conflict: state=\(result.state.rawValue) retry=none successor=pending "
                + "watermark=unchanged snapshot=unchanged"
        )
    }

    func testB52B7SerializationAndTransportFailuresStillRetry() async throws {
        for failure in [B52B7ErrorExecutor.Failure.serializationFailure, .transportTimeout] {
            let fixture = try await enqueueB52B7SettingsEdit()
            let database = fixture.database
            let settings = fixture.settings
            let operation = fixture.operation
            let executor = B52B7ErrorExecutor(failure)
            let remote = SupabaseRemoteMutationGateway(
                executor: executor,
                identifier: FixedIdentifierGenerator(value: UUID())
            )
            let engine = SynchronizationEngine(
                database: database,
                payloadProvider: LocalDatabaseOutboundPayloadProvider(database: database),
                remote: remote,
                clock: FixedClock(value: Phase1BFixture.now),
                random: FixedUnitRandom(value: 0)
            )
            let didWork = try await engine.synchronizeNext(
                profileID: settings.profileID,
                authenticatedUserID: Phase1BFixture.userID
            )
            XCTAssertTrue(didWork, failure.rawValue)
            let operations = try await database.operations(profileID: settings.profileID)
            let result = try XCTUnwrap(operations.first)
            XCTAssertEqual(result.state, .failedRecoverable, failure.rawValue)
            XCTAssertEqual(result.lastErrorCategory, .network, failure.rawValue)
            let retryAt = try XCTUnwrap(result.nextAttemptAt, failure.rawValue)
            XCTAssertGreaterThan(retryAt, Phase1BFixture.now)
            let earlyWork = try await engine.synchronizeNext(
                profileID: settings.profileID,
                authenticatedUserID: Phase1BFixture.userID
            )
            XCTAssertFalse(earlyWork, failure.rawValue)
            let retryEngine = SynchronizationEngine(
                database: database,
                payloadProvider: LocalDatabaseOutboundPayloadProvider(database: database),
                remote: remote,
                clock: FixedClock(value: retryAt),
                random: FixedUnitRandom(value: 0)
            )
            let retried = try await retryEngine.synchronizeNext(
                profileID: settings.profileID,
                authenticatedUserID: Phase1BFixture.userID
            )
            XCTAssertTrue(retried, failure.rawValue)
            let keys = await executor.requests.map(\.idempotencyKey)
            XCTAssertEqual(keys, [operation.idempotencyKey, operation.idempotencyKey], failure.rawValue)
            print("B52B7 \(failure.rawValue): state=\(result.state.rawValue) retry=scheduled identity=unchanged")
        }
    }

    private struct SettingsEditFixture {
        let database: LocalDatabase
        let settings: AppSettings
        let operation: SynchronizationOperation
    }

    private func enqueueB52B7SettingsEdit() async throws -> SettingsEditFixture {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        let profile = try await database.activateAuthenticatedProfile(
            userID: Phase1BFixture.userID,
            provider: .apple,
            sessionExpiresAt: Phase1BFixture.now.addingTimeInterval(3600),
            now: Phase1BFixture.now
        )
        let initial = try await database.settings(profileID: profile.id)
        var settings = try XCTUnwrap(initial)
        settings.revision += 1
        settings.hapticsEnabled.toggle()
        try await database.saveSettings(settings)
        let operation = b52b7SettingsOperation(profileID: profile.id, revision: settings.revision)
        try await database.enqueueLatestUpsert(operation)
        return SettingsEditFixture(database: database, settings: settings, operation: operation)
    }

    func b52b7SettingsOperation(profileID: UUID, revision: Int64) -> SynchronizationOperation {
        SynchronizationOperation(
            id: UUID(),
            profileID: profileID,
            entityType: .settings,
            entityID: profileID,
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

    func testB52B6DefaultSettingsFirstUploadRPCContract() async throws {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        let profile = try await database.activateAuthenticatedProfile(
            userID: Phase1BFixture.userID,
            provider: .apple,
            sessionExpiresAt: Phase1BFixture.now.addingTimeInterval(3600),
            now: Phase1BFixture.now
        )
        let loadedSettings = try await database.settings(profileID: profile.id)
        let settings = try XCTUnwrap(loadedSettings)
        XCTAssertNil(settings.preferredGroundingAssetID)
        let operation = SynchronizationOperation(
            id: UUID(),
            profileID: profile.id,
            entityType: .settings,
            entityID: profile.id,
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: 0,
            localRevision: 1,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: Phase1BFixture.now,
            updatedAt: Phase1BFixture.now
        )
        try await database.enqueueLatestUpsert(operation)
        let executor = SettingsKeyContractExecutor()
        let remote = SupabaseRemoteMutationGateway(
            executor: executor,
            identifier: FixedIdentifierGenerator(value: UUID())
        )
        let engine = SynchronizationEngine(
            database: database,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: database),
            remote: remote,
            clock: FixedClock(value: Phase1BFixture.now),
            random: FixedUnitRandom(value: 0)
        )
        _ = try await engine.synchronizeNext(profileID: profile.id, authenticatedUserID: Phase1BFixture.userID)
        let payloads = await executor.payloads
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(payloads.first)) as? [String: Any])
        XCTAssertTrue(payload["preferred_grounding_asset_id"] is NSNull)
        let operations = try await database.operations(profileID: profile.id)
        XCTAssertEqual(operations.first?.state, .synced)
    }

    func testB52B6ReplayAndNonNilAssetAtRPCBoundary() async throws {
        for scenario in ["new-null", "legacy-omission", "asset"] {
            let path = temporaryDatabasePath()
            let database = try LocalDatabase(path: path)
            let profile = try await database.activateAuthenticatedProfile(
                userID: Phase1BFixture.userID,
                provider: .apple,
                sessionExpiresAt: Phase1BFixture.now.addingTimeInterval(3600),
                now: Phase1BFixture.now
            )
            if scenario == "asset" {
                let loaded = try await database.settings(profileID: profile.id)
                var settings = try XCTUnwrap(loaded)
                settings.preferredGroundingAssetID = "fictional-asset"
                try await database.saveSettings(settings)
            }
            let operation = SynchronizationOperation(
                id: UUID(),
                profileID: profile.id,
                entityType: .settings,
                entityID: profile.id,
                operation: .upsert,
                idempotencyKey: UUID(),
                baseRevision: 0,
                localRevision: 1,
                state: .pending,
                attemptCount: 0,
                nextAttemptAt: nil,
                lastErrorCategory: nil,
                createdAt: Phase1BFixture.now,
                updatedAt: Phase1BFixture.now
            )
            try await database.enqueueLatestUpsert(operation)
            if scenario == "legacy-omission" {
                let claimedValue = try await claimInterruptedSettings(
                    database,
                    profileID: profile.id,
                    now: Phase1BFixture.now
                )
                let claimed = try XCTUnwrap(claimedValue)
                let provider = LocalDatabaseOutboundPayloadProvider(database: database)
                guard case let .settings(dto) = try await provider.payload(
                    for: claimed,
                    authenticatedUserID: Phase1BFixture.userID
                ) else { return XCTFail("Expected settings") }
                _ = try await database.settingsRequestSnapshot(
                    operation: claimed,
                    owner: Phase1BFixture.userID,
                    payload: dto
                )
                try await database.pool.write { db in
                    let data = try XCTUnwrap(Data.fetchOne(
                        db,
                        sql: "SELECT request FROM settings_outbound_requests WHERE operationID = ?",
                        arguments: [operation.id.uuidString]
                    ))
                    var snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    var payload = try XCTUnwrap(snapshot["payload"] as? [String: Any])
                    payload.removeValue(forKey: "preferred_grounding_asset_id")
                    snapshot["payload"] = payload
                    try db.execute(
                        sql: "UPDATE settings_outbound_requests SET request = ? WHERE operationID = ?",
                        arguments: [JSONSerialization.data(withJSONObject: snapshot), operation.id.uuidString]
                    )
                }
            }
            let executor = SettingsKeyContractExecutor(
                acceptLegacyOmission: scenario == "legacy-omission",
                loseFirstReply: scenario != "asset"
            )
            let remote = SupabaseRemoteMutationGateway(
                executor: executor,
                identifier: FixedIdentifierGenerator(value: UUID())
            )
            let first = SynchronizationEngine(
                database: database,
                payloadProvider: LocalDatabaseOutboundPayloadProvider(database: database),
                remote: remote,
                clock: FixedClock(value: Phase1BFixture.now),
                random: FixedUnitRandom(value: 0)
            )
            _ = try await first.synchronizeNext(profileID: profile.id, authenticatedUserID: Phase1BFixture.userID)
            if scenario != "asset" {
                let reopened = try LocalDatabase(path: path)
                let retry = SynchronizationEngine(
                    database: reopened,
                    payloadProvider: LocalDatabaseOutboundPayloadProvider(database: reopened),
                    remote: remote,
                    clock: FixedClock(value: Phase1BFixture.now.addingTimeInterval(120)),
                    random: FixedUnitRandom(value: 0)
                )
                _ = try await retry.synchronizeNext(profileID: profile.id, authenticatedUserID: Phase1BFixture.userID)
                let state = try await reopened.operations(profileID: profile.id)
                XCTAssertEqual(state.first?.state, .synced)
            }
            let payloads = await executor.payloads
            let keys = await executor.keys
            XCTAssertEqual(payloads.count, scenario != "asset" ? 2 : 1)
            if scenario != "asset" {
                XCTAssertEqual(payloads.first, payloads.last); XCTAssertEqual(
                    keys.first,
                    keys.last
                ); XCTAssertEqual(keys.first, operation.idempotencyKey)
            }
            let payload = try XCTUnwrap(try JSONSerialization
                .jsonObject(with: XCTUnwrap(payloads.first)) as? [String: Any])
            if scenario == "legacy-omission" {
                XCTAssertNil(payload["preferred_grounding_asset_id"])
            }
            if scenario == "asset" {
                XCTAssertEqual(
                    payload["preferred_grounding_asset_id"] as? String,
                    "fictional-asset"
                )
            }
            XCTAssertNil(payload["bedtime_reminders_enabled"])
            XCTAssertNil(payload["partner_contact"])
            let snapshot = try await database.pool.read { db in try Data.fetchOne(
                db,
                sql: "SELECT request FROM settings_outbound_requests WHERE operationID = ?",
                arguments: [operation.id.uuidString]
            ) }
            let text = try XCTUnwrap(String(bytes: XCTUnwrap(snapshot), encoding: .utf8))
            XCTAssertFalse(text.contains("bedtimeRemindersEnabled"))
            XCTAssertFalse(text.contains("partner"))
        }
    }

    func claimInterruptedSettings(
        _ database: LocalDatabase,
        profileID: UUID,
        now: Date
    ) async throws -> SynchronizationOperation? {
        let acquired = try await database.acquireSettingsWorkerLock()
        let ownership = try XCTUnwrap(acquired)
        return try await database.claimNextOperation(profileID: profileID, now: now, settingsOwnership: ownership)
    }
}

private actor B52B7ErrorExecutor: RemoteMutationRPCExecuting {
    enum Failure: String, Sendable {
        case settingsRevisionConflict
        case serializationFailure
        case transportTimeout
    }

    let failure: Failure
    private(set) var requests: [RemoteMutationRPCParameters] = []

    init(_ failure: Failure) {
        self.failure = failure
    }

    func execute(_ parameters: RemoteMutationRPCParameters) async throws -> RemoteMutationRPCResult {
        requests.append(parameters)
        switch failure {
        case .settingsRevisionConflict:
            throw PostgrestError(code: "40001", message: "settings revision conflict")
        case .serializationFailure:
            throw PostgrestError(code: "40001", message: "could not serialize access due to concurrent update")
        case .transportTimeout:
            throw URLError(.timedOut)
        }
    }
}

private actor SettingsKeyContractExecutor: RemoteMutationRPCExecuting {
    private(set) var payloads: [Data] = []
    private(set) var keys: [UUID] = []
    private var receipts: [UUID: Data] = [:]
    private let acceptLegacyOmission: Bool
    private let loseFirstReply: Bool
    init(acceptLegacyOmission: Bool = false, loseFirstReply: Bool = false) {
        self.acceptLegacyOmission = acceptLegacyOmission
        self.loseFirstReply = loseFirstReply
    }

    func execute(_ parameters: RemoteMutationRPCParameters) async throws -> RemoteMutationRPCResult {
        let data = try JSONEncoder().encode(parameters)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let payload = try XCTUnwrap(object["p_payload"] as? [String: Any])
        try payloads.append(JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
        keys.append(parameters.idempotencyKey)
        let preferredAsset = payload["preferred_grounding_asset_id"]
        let preferredAssetKind = preferredAsset == nil ? "absent" : (preferredAsset is NSNull ? "null" : "string")
        print("B52B6 RPC keys=\(payload.keys.sorted().joined(separator: ",")) preferred=\(preferredAssetKind)")
        let keys: Set = [
            "id",
            "owner_user_id",
            "preferred_grounding_asset_id",
            "preferred_modality",
            "haptics_enabled",
            "default_sleep_support",
            "default_post_episode_support",
            "revision",
        ]
        let acceptedKeys = acceptLegacyOmission ? keys.subtracting(["preferred_grounding_asset_id"]) : keys
        guard Set(payload.keys) == acceptedKeys, parameters.baseRevision == 0,
              parameters.entityRevision == 1 else { throw RemoteMutationError.validation }
        let encodedPayload = try XCTUnwrap(payloads.last)
        if let prior = receipts[parameters.idempotencyKey] {
            guard prior == encodedPayload else { throw RemoteMutationError.validation }
        } else {
            receipts[parameters.idempotencyKey] = encodedPayload
            if loseFirstReply {
                throw RemoteMutationError.network
            }
        }
        return RemoteMutationRPCResult(
            serverMutationID: parameters.receiptID,
            acceptedRevision: 1,
            acknowledgedAt: nil,
            purgeAfter: nil
        )
    }
}
