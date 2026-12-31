import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

final class ColdLaunchTests: XCTestCase {
    @MainActor
    func testSurvivingIdentityCannotLinkGuestOnLaunch() async throws {
        let namespace = "guest-\(UUID().uuidString)"
        let database = try LocalDatabase(path: LocalStoreLocation(namespace: namespace).databaseURL().path)
        let guest = Phase1BFixture.profile()
        try await database.createProfile(guest, settings: Phase1BFixture.settings())
        let model = makeTestAppModel(
            authService: ScriptedOAuthSessionService(restoreResult: .fresh(Phase1BFixture.session())),
            store: makeTestPhase1Store(namespace: namespace)
        )
        model.activate()
        await waitForAppModel { model.launchDestination != .loading }
        XCTAssertEqual(model.launchDestination, .splash)
        XCTAssertNil(model.userID)
        let retained = try await database.activeProfile()
        XCTAssertEqual(retained, guest)
        let operations = try await database.operations(profileID: guest.id)
        XCTAssertTrue(operations.isEmpty)
    }

    @MainActor
    func testRestoreNeverRecreatesProfileRemovedDuringActivation() async throws {
        let namespace = "removed-\(UUID().uuidString)"
        let store = makeTestPhase1Store(namespace: namespace)
        let session = Phase1BFixture.session()
        let profileID = try await store.resume(session: session).profile.id
        let database = try LocalDatabase(path: LocalStoreLocation(namespace: namespace).databaseURL().path)
        await store.setResumeInterception { stage in
            if stage == .willActivate {
                try await database.removeProfileFromDevice(profileID: profileID, expectedUserID: session.userID)
            }
        }
        let model = makeTestAppModel(
            authService: ScriptedOAuthSessionService(restoreResult: .fresh(session)),
            store: store
        )
        model.activate()
        await waitForAppModel { model.launchDestination != .loading }
        XCTAssertEqual(model.accountAccessState, .wrongAccount)
        XCTAssertNil(model.userID)
        let remaining = try await database.activeProfile()
        XCTAssertNil(remaining)
    }

    private func seedBuild35(namespace: String) async throws {
        let path = try LocalStoreLocation(namespace: namespace).databaseURL().path
        let session = Phase1BFixture.session()
        let profileID = Phase1BFixture.profileID
        do {
            let queue = try DatabaseQueue(path: path)
            try LocalSchema.migrator().migrate(queue, upTo: "v10_alarm_schedules")
            try await queue.write { db in
                var profile = Phase1BFixture.profile()
                profile.ownership = .accountLinked
                profile.accountUserID = session.userID
                profile.accountLinkState = .linked
                try LocalProfileRecord(profile).insert(db)
                try db.execute(sql: """
                INSERT INTO app_settings (profileID, preferredModality, hapticsEnabled,
                    lastSelectedHistoryPeriod, updatedAt, revision)
                VALUES (?, 'silent', 0, 'sevenDays', ?, 1)
                """, arguments: [profileID.uuidString, Phase1BFixture.now.timeIntervalSince1970])
                var request = SynchronizationOperationRecord(
                    Phase1BFixture.operation(state: .failedRecoverable, attemptCount: 1)
                )
                request.entityType = SyncEntityType.settings.rawValue
                request.entityID = profileID.uuidString
                request.lastErrorCategory = SyncErrorCategory.network.rawValue
                try request.insert(db)
            }
        }
    }

    func testUpgradeFromV10WithInterruptedInitialSettingsSyncCanLaunchTwice() async throws {
        let namespace = "test-launch-upgrade-\(UUID().uuidString)"
        try await seedBuild35(namespace: namespace)
        let path = try LocalStoreLocation(namespace: namespace).databaseURL().path
        let session = Phase1BFixture.session()
        let profileID = Phase1BFixture.profileID
        for _ in 0 ..< 2 {
            let snapshot = try await makeTestPhase1Store(namespace: namespace).resume(session: session)
            XCTAssertEqual(snapshot.profile.id, profileID)
            XCTAssertEqual(snapshot.settings, Phase1BFixture.settings())
            let database = try LocalDatabase(path: path)
            let operations = try await database.operations(profileID: profileID)
            let settings = operations.filter { $0.entityType == .settings }
            XCTAssertEqual(settings.count, 1)
            XCTAssertEqual(settings.first?.idempotencyKey, Phase1BFixture.key)
            XCTAssertEqual(settings.first?.state, .conflicted)
            XCTAssertEqual(operations.filter { $0.entityType == .profile }.count, 1)
        }
    }

    func testBuild35UpgradeRecoversMissingRemoteSettings() async throws {
        try await verifyUpgrade(viaBuild41: false, existingRemote: false)
    }

    func testBuild41UpgradeRecoversAlreadyMigratedSettings() async throws {
        try await verifyUpgrade(viaBuild41: true, existingRemote: false)
    }

    func testBuild41UpgradeDoesNotOverwriteExistingRemoteSettings() async throws {
        try await verifyUpgrade(viaBuild41: true, existingRemote: true)
    }

    func testRecoveryKeepsNewerPendingEditAndRejectsAnotherOwner() async throws {
        let namespace = "test-newer-edit-\(UUID().uuidString)"
        try await seedBuild35(namespace: namespace)
        let path = try LocalStoreLocation(namespace: namespace).databaseURL().path
        let database = try LocalDatabase(path: path)
        let profileID = Phase1BFixture.profileID
        var edited = Phase1BFixture.settings(revision: 2)
        edited.hapticsEnabled = true
        edited.bedtimeRemindersEnabled = false
        try await database.saveSettings(edited)
        let edit = SynchronizationOperation(
            id: UUID(),
            profileID: profileID,
            entityType: .settings,
            entityID: profileID,
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: 1,
            localRevision: 2,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
        try await database.enqueueLatestUpsert(edit)
        let before = try await database.operations(profileID: profileID)
        do {
            try await database.prepareLegacySettingsRecovery(profileID: profileID, owner: UUID())
            XCTFail("Unexpected recovery for another account")
        } catch AuthenticationError.wrongAccount {}
        let unchanged = try await database.operations(profileID: profileID)
        XCTAssertEqual(unchanged, before)
        try await database.prepareLegacySettingsRecovery(profileID: profileID, owner: Phase1BFixture.userID)
        let after = try await database.operations(profileID: profileID)
        XCTAssertEqual(after.count, 2)
        XCTAssertEqual(after.first { $0.id == edit.id }?.idempotencyKey, edit.idempotencyKey)
        XCTAssertEqual(after.first { $0.id == edit.id }?.state, .pending)
        XCTAssertEqual(after.first { $0.id == Phase1BFixture.operationID }?.state, .deleted)
        let stored = try await database.settings(profileID: profileID)
        XCTAssertEqual(stored, edited)
    }

    func testRecoveryInsertFailureRollsBackOriginalQueueAndSettings() async throws {
        let namespace = "test-repair-fault-\(UUID().uuidString)"
        try await seedBuild35(namespace: namespace)
        let path = try LocalStoreLocation(namespace: namespace).databaseURL().path
        let database = try LocalDatabase(path: path)
        let profileID = Phase1BFixture.profileID
        let before = try await database.operations(profileID: profileID)
        let queue = try DatabaseQueue(path: path)
        try await queue.write { db in
            try db.execute(sql: """
            CREATE TRIGGER fail_recovery BEFORE INSERT ON sync_operations
            WHEN NEW.entityType = 'settings'
            BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END
            """)
        }
        do {
            try await database.prepareLegacySettingsRecovery(profileID: profileID, owner: Phase1BFixture.userID)
            XCTFail("Expected simulated queue failure")
        } catch LocalDatabaseError.writeFailed {}
        let after = try await database.operations(profileID: profileID)
        let settings = try await database.settings(profileID: profileID)
        XCTAssertEqual(after, before)
        XCTAssertEqual(settings, Phase1BFixture.settings())
    }

    private func verifyUpgrade(viaBuild41: Bool, existingRemote: Bool) async throws {
        let namespace = "test-sync-upgrade-\(UUID().uuidString)"
        try await seedBuild35(namespace: namespace)
        let path = try LocalStoreLocation(namespace: namespace).databaseURL().path
        let session = Phase1BFixture.session()
        let profileID = Phase1BFixture.profileID
        if viaBuild41 {
            let queue = try DatabaseQueue(path: path)
            try LocalSchema.migrator().migrate(queue, upTo: "v12_settings_replay")
            let state = try await queue.read { db in
                try String.fetchOne(db, sql: "SELECT state FROM sync_operations WHERE entityType = 'settings'")
            }
            XCTAssertEqual(state, "conflicted")
        }
        let remote = UpgradeGateway(existingRemote: existingRemote)
        let expectedState: SynchronizationState = existingRemote ? .conflicted : .synced
        for _ in 0 ..< 2 {
            let store = IntegratedPhase1Store(
                location: LocalStoreLocation(namespace: namespace),
                preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
                remote: remote
            )
            let snapshot = try await store.resume(session: session)
            XCTAssertEqual(snapshot.profile.id, profileID)
            XCTAssertEqual(snapshot.settings, Phase1BFixture.settings(revision: 2))
            let database = try LocalDatabase(path: path)
            for _ in 0 ..< 200 {
                let rows = try await database.operations(profileID: profileID)
                let current = rows.first { $0.entityType == .settings && $0.localRevision == 2 }
                if current?.state == expectedState {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let rows = try await database.operations(profileID: profileID).filter { $0.entityType == .settings }
            XCTAssertEqual(rows.count, 2)
            let original = try XCTUnwrap(rows.first { $0.localRevision == 1 })
            XCTAssertEqual(original.idempotencyKey, Phase1BFixture.key)
            XCTAssertEqual(original.state, .deleted)
            let replacement = try XCTUnwrap(rows.first { $0.localRevision == 2 })
            XCTAssertEqual(replacement.state, expectedState)
            XCTAssertNotEqual(replacement.idempotencyKey, original.idempotencyKey)
        }
        let requests = await remote.settingsRequests
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.operation.baseRevision, 0)
        XCTAssertEqual(request.operation.localRevision, 1)
        let data = try JSONEncoder().encode(request.payload)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertTrue(payload["preferred_grounding_asset_id"] is NSNull)
        XCTAssertEqual(payload["preferred_modality"] as? String, "silent")
    }

    @MainActor
    func testRelaunchAfterInitialSyncConflictsPreservesProfileAndQueue() async throws {
        let namespace = "test-launch-conflict-\(UUID().uuidString)"
        let session = Phase1BFixture.session()
        let initial = try await makeTestPhase1Store(namespace: namespace).resume(session: session)
        let profileID = initial.profile.id
        let path = try LocalStoreLocation(namespace: namespace).databaseURL().path
        let database = try LocalDatabase(path: path)
        let engine = SynchronizationEngine(
            database: database,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: database),
            remote: ScriptedRemoteMutationGateway(.failure(.conflict(remoteRevision: nil))),
            clock: SystemPhase1BClock(),
            random: SystemUnitIntervalRandom()
        )
        for _ in 0 ..< 2 {
            _ = try await engine.synchronizeNext(profileID: profileID, authenticatedUserID: session.userID)
        }
        let conflicts = try await database.operations(profileID: profileID)
        XCTAssertEqual(conflicts.count, 2)
        XCTAssertTrue(conflicts.allSatisfy { $0.state == .conflicted })

        let model = makeTestAppModel(
            authService: ScriptedOAuthSessionService(restoreResult: .fresh(session)),
            store: makeTestPhase1Store(namespace: namespace)
        )
        model.activate()
        await waitForAppModel { model.launchDestination != .loading }
        XCTAssertEqual(model.launchDestination, .question(.episodeFrequency))
        XCTAssertEqual(model.profileID, profileID)
        XCTAssertEqual(model.settings, initial.settings)
        let after = try await database.operations(profileID: profileID)
        XCTAssertEqual(after, conflicts)
    }

    // MARK: - IntegratedPhase1Store resume returns quickly even when sync hangs

    func testResumeReturnsWithoutWaitingOnSync() async throws {
        let hangingGateway = ScriptedRemoteMutationGateway(.suspend)
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: "test-fast-resume-\(UUID().uuidString)"),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: hangingGateway
        )
        let session = Phase1BFixture.session()

        let start = CFAbsoluteTimeGetCurrent()
        let snapshot = try await store.resume(session: session)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertEqual(snapshot.profile.accountUserID, session.userID)
        XCTAssertLessThan(elapsed, 5.0, "resume must return within 5 s even when sync hangs")
    }

    func testResumeThrowsWrongAccountSynchronously() async throws {
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: "test-wrong-acct-\(UUID().uuidString)"),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: ScriptedRemoteMutationGateway(.acknowledge)
        )
        let sessionA = Phase1BFixture.session(userID: Phase1BFixture.userID)
        _ = try await store.resume(session: sessionA)

        let otherUserID = UUID()
        let sessionB = AuthenticationSessionMaterial(
            userID: otherUserID,
            provider: .apple,
            accessToken: "other-access",
            refreshToken: "other-refresh",
            expiresAt: Date().addingTimeInterval(3600)
        )
        do {
            _ = try await store.resume(session: sessionB)
            XCTFail("Expected wrongAccount error")
        } catch let error as AuthenticationError {
            XCTAssertEqual(error, .wrongAccount)
        }
    }

    // MARK: - AppModel.activate transitions to .home without awaiting slow sync

    @MainActor
    func testActivateTransitionsToHomeWithoutSlowSync() async {
        let hangingGateway = ScriptedRemoteMutationGateway(.suspend)
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: "test-fast-activate-\(UUID().uuidString)"),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: hangingGateway
        )
        let session = Phase1BFixture.session()
        // Seed the store so there's a valid profile
        _ = try? await store.resume(session: session)

        let authService = ScriptedOAuthSessionService(
            restoreResult: .fresh(session)
        )
        let model = makeTestAppModel(authService: authService, store: store)
        model.activate()

        await waitForAppModel {
            model.launchDestination == LaunchDestination.home
                || model.launchDestination == LaunchDestination.question(.episodeFrequency)
        }

        XCTAssertNotEqual(model.launchDestination, LaunchDestination.loading)
        XCTAssertNotNil(model.profileID)
    }

    @MainActor
    func testActivateKeychainFailureLandsOnRecoverableErrorWithoutSigningOut() async throws {
        let store = makeTestPhase1Store(namespace: "test-keychain-lock-\(UUID().uuidString)")
        _ = try await store.resume(session: Phase1BFixture.session())
        let authService = ScriptedOAuthSessionService(
            restoreError: AuthenticationError.keychainFailure
        )
        let model = makeTestAppModel(authService: authService, store: store)
        model.activate()

        await waitForAppModel {
            model.launchDestination == LaunchDestination.recoverableError
        }

        XCTAssertEqual(model.launchDestination, .recoverableError)
        XCTAssertNotEqual(model.launchDestination, .authentication)
        XCTAssertNotEqual(model.accountAccessState, .expired)
        XCTAssertEqual(
            model.feedbackMessage,
            "Your protected session is temporarily locked. Unlock your device and tap Try again."
        )
    }
}

private actor UpgradeGateway: RemoteMutationGateway {
    let existingRemote: Bool
    private(set) var settingsRequests: [RemoteMutationRequest] = []
    private let success = ScriptedRemoteMutationGateway(.acknowledge)

    init(existingRemote: Bool) {
        self.existingRemote = existingRemote
    }

    func apply(_ request: RemoteMutationRequest) async throws -> RemoteMutationAcknowledgment {
        if request.operation.entityType == .settings {
            settingsRequests.append(request)
            if existingRemote {
                throw RemoteMutationError.conflict(remoteRevision: 3)
            }
        }
        return try await success.apply(request)
    }
}
