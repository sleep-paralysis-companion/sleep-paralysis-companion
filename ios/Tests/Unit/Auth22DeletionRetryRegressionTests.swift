import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-2.2 Checkpoint 1 deterministic regression tests against `AppModel`'s
/// actual deletion and retry actions.
///
/// Synthetic A/B identities, isolated temporary GRDB databases, fake reminder
/// scheduler counters, real local audio fixtures, and blocked SDK transports.
/// Zero timing sleeps: all suspensions use deterministic `CheckedContinuation`
/// gates released in `defer` / `addTeardownBlock`.
final class Auth22DeletionRetryRegressionTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8A, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    override func setUp() {
        super.setUp()
        addTeardownBlock { @MainActor in
            UserDefaults.standard.removeObject(forKey: AppModel.localDeletionCleanupPendingKey)
        }
    }

    private func sessionMaterial(userID: UUID, expiresAt: Date? = nil) -> AuthenticationSessionMaterial {
        let isA = userID == userA
        return AuthenticationSessionMaterial(
            userID: userID,
            provider: .google,
            accessToken: isA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshToken: isA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: expiresAt ?? fixedNow.addingTimeInterval(3600)
        )
    }

    private func sdkSession(userID: UUID, expiresAt: Date? = nil) throws -> Session {
        try Auth01Markers.sdkSession(
            userID: userID,
            provider: .google,
            accessMarker: userID == userA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: userID == userA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: expiresAt ?? fixedNow.addingTimeInterval(3600)
        )
    }

    private func seedAudioFixture(profileID: UUID) throws -> URL {
        let root = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = root
            .appendingPathComponent("SleepParalysisCompanion", isDirectory: true)
            .appendingPathComponent("PersonalAudio", isDirectory: true)
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(UUID().uuidString).m4a")
        try Data("synthetic-audio-fixture".utf8).write(to: file)
        return file
    }

    private func removeAudioFixture(profileID: UUID) {
        guard let root = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        ) else { return }
        let dir = root
            .appendingPathComponent("SleepParalysisCompanion", isDirectory: true)
            .appendingPathComponent("PersonalAudio", isDirectory: true)
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    private func seedSDK(harness: Auth01Harness, userID: UUID, expiresAt: Date? = nil) throws {
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userID,
            provider: .google,
            accessMarker: userID == userA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: userID == userA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: expiresAt ?? Date(timeIntervalSince1970: 2_000_000_000)
        ))
    }

    private struct SignedInSetup {
        let harness: Auth01Harness
        let faultStore: Auth21FaultSessionStore
        let service: SupabaseOAuthSessionService
        let scheduler: Auth22RecordingReminderScheduler
        let model: AppModel
        let profileID: UUID
        let audioURL: URL
    }

    private struct RebuiltSetup {
        let model: AppModel
        let service: SupabaseOAuthSessionService
        let store: IntegratedPhase1Store
    }

    @MainActor
    private func makeSignedInSetup(
        scheduler: Auth22RecordingReminderScheduler? = nil,
        faultStore: Auth21FaultSessionStore? = nil,
        harness: Auth01Harness? = nil
    ) async throws -> SignedInSetup {
        let resolvedHarness = harness ?? makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let resolvedFaultStore = faultStore ?? Auth21FaultSessionStore(keychain: resolvedHarness.keychain)
        let resolvedScheduler = scheduler ?? Auth22RecordingReminderScheduler()
        let service = try SupabaseOAuthSessionService(
            client: resolvedHarness.client,
            sessionStore: resolvedFaultStore,
            oauthAuthenticator: Auth01PersistenceMirroringAuthenticator(
                storage: resolvedHarness.sdkStorage,
                storageKey: resolvedHarness.sdkStorageKey,
                behavior: .success(sdkSession(userID: userA))
            ),
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let snapshot = try await resolvedHarness.store.resume(session: sessionMaterial(userID: userA))
        try await auth01CompleteOnboarding(
            harness: resolvedHarness,
            profileID: snapshot.profile.id,
            userID: userA
        )
        try await resolvedHarness.store.saveCheckIn(
            auth01Sentinel(profileID: snapshot.profile.id),
            userID: userA
        )
        let audioURL = try seedAudioFixture(profileID: snapshot.profile.id)
        let model = makeTestAppModel(
            authService: service,
            store: resolvedHarness.store,
            reminders: SleepReminderService(scheduler: resolvedScheduler)
        )
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        await model.activeSignInTask?.value
        return SignedInSetup(
            harness: resolvedHarness,
            faultStore: resolvedFaultStore,
            service: service,
            scheduler: resolvedScheduler,
            model: model,
            profileID: snapshot.profile.id,
            audioURL: audioURL
        )
    }

    @MainActor
    private func makeRebuiltModel(
        harness: Auth01Harness,
        scheduler: Auth22RecordingReminderScheduler,
        faultStore: Auth21FaultSessionStore? = nil
    ) -> RebuiltSetup {
        let (rebuiltClient, _) = makeAuth01IsolatedClient(
            storageKey: harness.sdkStorageKey,
            storage: harness.sdkStorage,
            host: harness.sdkHost
        )
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain())
        )
        let sessionStore: any SessionSecretStore = faultStore ?? KeychainSessionStore(keychain: harness.keychain)
        let service = SupabaseOAuthSessionService(
            client: rebuiltClient,
            sessionStore: sessionStore,
            oauthAuthenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let model = makeTestAppModel(
            authService: service,
            store: store,
            reminders: SleepReminderService(scheduler: scheduler)
        )
        return RebuiltSetup(model: model, service: service, store: store)
    }

    /// 1a. Start deletion for A, park session cleanup, replace A with B,
    /// finish the original refusal, then invoke `retryRecoverableError`.
    /// B's credentials, SDK session, and local profile/data must survive.
    @MainActor
    func testRetryAfterAToBReplacementPreservesB() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        let gate = Auth22ParkGate()
        addTeardownBlock { gate.releaseAll() }
        await setup.service.setDeletionCleanupInterception { await gate.park() }

        let blockedBefore = setup.harness.blockedRequestCount
        setup.model.deleteAllLocalData()
        await gate.waitUntilEntered(count: 1)

        // Replace A with B during the parked cleanup await.
        let attemptB = UUID()
        let expiryB = fixedNow.addingTimeInterval(7200)
        try setup.harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userB,
            provider: .google,
            expiresAt: expiryB
        ))
        await setup.service.markAcceptedAttempt(attemptB)
        try seedSDK(harness: setup.harness, userID: userB, expiresAt: Date(timeIntervalSince1970: 2_000_000_000))
        let snapshotB = try await setup.harness.store.resume(
            session: sessionMaterial(userID: userB, expiresAt: expiryB)
        )
        let profileB = snapshotB.profile.id

        gate.releaseAll()
        await waitForAppModel { setup.model.launchDestination == .recoverableError }
        XCTAssertEqual(try setup.harness.sessionStore.readIdentity()?.userID, userB)
        XCTAssertEqual(setup.harness.client.auth.currentSession?.user.id, userB)

        // Now invoke the model's actual retry action (no interception).
        await setup.service.setDeletionCleanupInterception(nil)
        setup.model.retryRecoverableError()
        await waitForAppModel {
            !setup.model.isDeletionCleanupRunning &&
                setup.model.deletionCleanupFailure == .ownershipConflict
        }

        XCTAssertEqual(
            try setup.harness.sessionStore.readIdentity()?.userID,
            userB,
            "Retry must never clear replacement identity B."
        )
        XCTAssertEqual(
            setup.harness.client.auth.currentSession?.user.id,
            userB,
            "Retry must never sign out replacement SDK session B."
        )
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: setup.harness.namespace))
        let survivingProfileB = try await probe.profile(id: profileB)
        XCTAssertNotNil(survivingProfileB, "Retry must never wipe replacement profile B.")
        XCTAssertEqual(setup.harness.blockedRequestCount, blockedBefore, "No logout request for B.")
        XCTAssertNotEqual(
            setup.model.launchDestination,
            .splash,
            "Pending ownership conflict must not claim completion."
        )
        XCTAssertNil(
            setup.model.localDeletionRecoveryPresentation?.actionTitle,
            "Ownership conflict must not invite an unsafe retry."
        )
    }

    /// 1b. Repeat with a newer same-user acceptance A2.
    @MainActor
    func testRetryAfterNewerSameUserAcceptancePreservesA2() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        let gate = Auth22ParkGate()
        addTeardownBlock { gate.releaseAll() }
        await setup.service.setDeletionCleanupInterception { await gate.park() }

        setup.model.deleteAllLocalData()
        await gate.waitUntilEntered(count: 1)

        let attemptA2 = UUID()
        let renewedExpiry = fixedNow.addingTimeInterval(7200)
        let renewedRecord = AuthenticationIdentityRecord(
            userID: userA,
            provider: .google,
            expiresAt: renewedExpiry
        )
        try setup.harness.sessionStore.writeIdentity(renewedRecord)
        await setup.service.markAcceptedAttempt(attemptA2)

        gate.releaseAll()
        await waitForAppModel { setup.model.launchDestination == .recoverableError }
        XCTAssertEqual(try setup.harness.sessionStore.readIdentity(), renewedRecord)

        await setup.service.setDeletionCleanupInterception(nil)
        setup.model.retryRecoverableError()
        await waitForAppModel {
            !setup.model.isDeletionCleanupRunning &&
                setup.model.deletionCleanupFailure == .ownershipConflict
        }

        XCTAssertEqual(
            try setup.harness.sessionStore.readIdentity(),
            renewedRecord,
            "Retry must never clear newer same-user acceptance A2."
        )
        let tracked = await setup.service.trackedAcceptedAttemptID
        XCTAssertEqual(tracked, attemptA2, "Newer accepted attempt A2 must stay tracked.")
        XCTAssertEqual(setup.harness.client.auth.currentSession?.user.id, userA)
        XCTAssertNotEqual(setup.model.launchDestination, .splash)
        XCTAssertNil(setup.model.localDeletionRecoveryPresentation?.actionTitle)
    }

    /// 1c. Rebuild model, service, and store after A->B replacement, then retry.
    @MainActor
    func testRetryAfterRebuildWithReplacedBPreservesB() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        let gate = Auth22ParkGate()
        addTeardownBlock { gate.releaseAll() }
        await setup.service.setDeletionCleanupInterception { await gate.park() }

        setup.model.deleteAllLocalData()
        await gate.waitUntilEntered(count: 1)

        let expiryB = fixedNow.addingTimeInterval(7200)
        try setup.harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userB,
            provider: .google,
            expiresAt: expiryB
        ))
        try seedSDK(harness: setup.harness, userID: userB, expiresAt: Date(timeIntervalSince1970: 2_000_000_000))
        let snapshotB = try await setup.harness.store.resume(
            session: sessionMaterial(userID: userB, expiresAt: expiryB)
        )
        let profileB = snapshotB.profile.id

        gate.releaseAll()
        await waitForAppModel { setup.model.launchDestination == .recoverableError }
        await setup.service.setDeletionCleanupInterception(nil)

        let rebuiltModel = makeRebuiltModel(harness: setup.harness, scheduler: setup.scheduler).model
        rebuiltModel.activate()
        await waitForAppModel { rebuiltModel.launchDestination == .recoverableError }

        rebuiltModel.retryRecoverableError()
        await waitForAppModel {
            !rebuiltModel.isDeletionCleanupRunning &&
                rebuiltModel.deletionCleanupFailure == .ownershipConflict
        }

        XCTAssertEqual(try setup.harness.sessionStore.readIdentity()?.userID, userB)
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: setup.harness.namespace))
        let survivingProfileB = try await probe.profile(id: profileB)
        XCTAssertNotNil(survivingProfileB, "Rebuilt retry must never wipe B's profile.")
        XCTAssertNotEqual(rebuiltModel.launchDestination, .splash)
        XCTAssertNil(rebuiltModel.localDeletionRecoveryPresentation?.actionTitle)
    }

    /// 1d. Replacement already present before the cleanup service takes its first snapshot.
    @MainActor
    func testReplacementBeforeFirstCleanupSnapshotPreservesB() async throws {
        let scheduler = Auth22RecordingReminderScheduler()
        let reminderGate = Auth22ParkGate()
        addTeardownBlock { reminderGate.releaseAll() }

        let setup = try await makeSignedInSetup(scheduler: scheduler)
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        // Home is published before the sign-in reminder refresh finishes. Only
        // deletion's removal should park, after its target has been captured.
        await waitForAppModel { scheduler.removalCount == 1 }
        scheduler.resetCount()
        scheduler.parkGate = reminderGate

        setup.model.deleteAllLocalData()
        await reminderGate.waitUntilEntered(count: 1)
        XCTAssertEqual(setup.model.deletionCleanupRecord?.target.userID, userA)
        XCTAssertEqual(scheduler.removalCount, 1)

        // Replace A with B BEFORE clearLocalSessionAfterDeletion ever runs.
        try setup.harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userB,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(7200)
        ))
        try seedSDK(harness: setup.harness, userID: userB, expiresAt: Date(timeIntervalSince1970: 2_000_000_000))

        reminderGate.releaseAll()
        await waitForAppModel {
            setup.model.launchDestination == .recoverableError && !setup.model.isDeletionCleanupRunning
        }
        XCTAssertEqual(setup.model.deletionCleanupFailure, .ownershipConflict)

        XCTAssertEqual(
            try setup.harness.sessionStore.readIdentity()?.userID,
            userB,
            "Deletion authorized for A must never clear B even when B replaces A before the first cleanup snapshot."
        )
        XCTAssertEqual(setup.harness.client.auth.currentSession?.user.id, userB)
    }

    /// 1e. Coexisting identity and legacy slots with different owners.
    @MainActor
    func testClearLocalSessionPreservesLegacySlotOwnedByDifferentUser() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let faultStore = Auth21FaultSessionStore(keychain: harness.keychain)
        try faultStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        try faultStore.writeLegacyForTest(sessionMaterial(userID: userB))
        let service = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: faultStore,
            oauthAuthenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )

        let result = await Task {
            try await service.clearLocalSessionAfterDeletion(expectedUserID: userA)
        }.result

        if case .failure = result {
            // Refusing is safe when slots disagree.
        }
        XCTAssertEqual(
            try faultStore.readLegacyMaterial()?.userID,
            userB,
            "Clearing A must never delete a coexisting legacy slot belonging to B."
        )
    }

    /// 2a. With a verified protected cleanup record, failing reminders then
    /// clearing the Keychain slot before retry MUST finish deleting the
    /// originally authorized target rather than skipping cleanup.
    @MainActor
    func testReminderFailureThenMissingSlotCompletesAuthorizedTarget() async throws {
        let scheduler = Auth22RecordingReminderScheduler()
        scheduler.failNextRemoval = true
        let setup = try await makeSignedInSetup(scheduler: scheduler)
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }

        setup.model.deleteAllLocalData()
        await waitForAppModel { setup.model.launchDestination == .recoverableError }
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: setup.harness.namespace))
        let survivingBefore = try await probe.profile(id: setup.profileID)
        XCTAssertNotNil(survivingBefore, "DB must still exist after reminder failure.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: setup.audioURL.path))

        // Simulate missing Keychain slot on retry, with reminders now succeeding.
        try setup.harness.sessionStore.delete()
        scheduler.failNextRemoval = false
        setup.model.retryRecoverableError()
        await waitForAppModel { setup.model.launchDestination == .splash }

        let remainingAfter = try await probe.profile(id: setup.profileID)
        XCTAssertNil(remainingAfter, "Verified record must finish wiping the authorized DB.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: setup.audioURL.path))
        XCTAssertNil(try setup.harness.sessionStore.readDeletionCleanupState())
        XCTAssertFalse(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))
    }

    /// 2b. A bare legacy Boolean-only marker without a protected cleanup
    /// record MUST never authorize a wipe or clear itself to completion.
    @MainActor
    func testUnverifiedLegacyBooleanMarkerPreservesDataAndBlocksRetry() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        try setup.harness.sessionStore.delete()
        UserDefaults.standard.set(true, forKey: AppModel.localDeletionCleanupPendingKey)

        let rebuilt = makeRebuiltModel(harness: setup.harness, scheduler: setup.scheduler).model
        rebuilt.activate()
        await waitForAppModel {
            rebuilt.launchDestination == .recoverableError &&
                rebuilt.deletionCleanupFailure == .unverifiedLegacyMarker
        }
        rebuilt.retryRecoverableError()
        await waitForAppModel { !rebuilt.isDeletionCleanupRunning }

        XCTAssertEqual(rebuilt.launchDestination, .recoverableError)
        XCTAssertEqual(rebuilt.deletionCleanupFailure, .unverifiedLegacyMarker)
        XCTAssertNil(rebuilt.localDeletionRecoveryPresentation?.actionTitle)
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: setup.harness.namespace))
        let surviving = try await probe.profile(id: setup.profileID)
        XCTAssertNotNil(surviving, "Boolean-only marker must never wipe the database.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: setup.audioURL.path))
        XCTAssertTrue(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))
    }

    /// 2c. Thrown profile lookup before DB wipe halts safely without
    /// orphaning audio or wiping the database.
    @MainActor
    func testProfileLookupFailureStopsBeforeAudioOrDatabaseWipe() async throws {
        let scheduler = Auth22RecordingReminderScheduler()
        let setup = try await makeSignedInSetup(scheduler: scheduler)
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        await setup.harness.store.setProfileLookupInterception {
            throw LocalDatabaseError.corruptOrUnreadable
        }

        setup.model.deleteAllLocalData()
        await waitForAppModel { setup.model.launchDestination == .recoverableError }

        XCTAssertEqual(setup.model.deletionCleanupFailure, .retryableStep)
        XCTAssertTrue(FileManager.default.fileExists(atPath: setup.audioURL.path))
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: setup.harness.namespace))
        let surviving = try await probe.profile(id: setup.profileID)
        XCTAssertNotNil(surviving, "Lookup failure must never wipe DB or orphan audio.")

        await setup.harness.store.setProfileLookupInterception(nil)
        setup.model.retryRecoverableError()
        await waitForAppModel { setup.model.launchDestination == .splash }
        let removed = try await probe.profile(id: setup.profileID)
        XCTAssertNil(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: setup.audioURL.path))
    }

    /// 2d. Failure to persist the cleanup record before destructive work
    /// leaves all data untouched and sets no pending flag.
    @MainActor
    func testPersistenceFailureBeforeStartLeavesDataUntouched() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        // Publication starts reminder reconciliation in a separate task. Observe its
        // removal before counting any removal caused by the deletion attempt.
        await waitForAppModel { setup.scheduler.removalCount == 1 }
        setup.scheduler.resetCount()
        setup.faultStore.failCleanupWrites = true

        setup.model.deleteAllLocalData()
        await waitForAppModel { !setup.model.isDeletionCleanupRunning }

        XCTAssertEqual(setup.model.launchDestination, .home)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))
        XCTAssertEqual(setup.scheduler.removalCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: setup.audioURL.path))
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: setup.harness.namespace))
        let surviving = try await probe.profile(id: setup.profileID)
        XCTAssertNotNil(surviving)
    }

    /// 2e. Protected cleanup record stores no secret token markers.
    @MainActor
    func testCleanupRecordContainsNoTokenMaterial() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        setup.faultStore.failDeletes = true

        setup.model.deleteAllLocalData()
        await waitForAppModel { setup.model.launchDestination == .recoverableError }

        let record = try XCTUnwrap(setup.harness.sessionStore.readDeletionCleanupState())
        let encoded = try JSONEncoder().encode(record)
        let raw = try XCTUnwrap(String(bytes: encoded, encoding: .utf8))
        XCTAssertFalse(raw.contains(Auth01Markers.accessA))
        XCTAssertFalse(raw.contains(Auth01Markers.refreshA))
        XCTAssertTrue(record.progress.remindersCompleted)
        XCTAssertTrue(record.progress.audioCompleted)
        XCTAssertTrue(record.progress.exportsCompleted)
        XCTAssertTrue(record.progress.databaseCompleted)
        XCTAssertTrue(record.progress.paywallFlagCompleted)
        XCTAssertFalse(record.progress.sessionCompleted)
    }

    /// 2b. Fail reminders before GRDB wipe, then lock Keychain reads on retry.
    @MainActor
    func testReminderFailureThenLockedReadPreservesDatabaseAndAudio() async throws {
        let scheduler = Auth22RecordingReminderScheduler()
        scheduler.failNextRemoval = true
        let setup = try await makeSignedInSetup(scheduler: scheduler)
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }

        setup.model.deleteAllLocalData()
        await waitForAppModel { setup.model.launchDestination == .recoverableError }

        setup.faultStore.failReads = true
        setup.model.retryRecoverableError()
        await waitForAppModel {
            !setup.model.isDeletionCleanupRunning &&
                setup.model.deletionCleanupFailure == .storageLocked
        }

        XCTAssertEqual(setup.model.launchDestination, .recoverableError)
        XCTAssertEqual(setup.model.deletionCleanupFailure, .storageLocked)
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: setup.harness.namespace))
        let surviving = try await probe.profile(id: setup.profileID)
        XCTAssertNotNil(surviving)
        XCTAssertTrue(FileManager.default.fileExists(atPath: setup.audioURL.path))
        XCTAssertTrue(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))
    }

    /// 2c. When only Keychain cleanup failed after GRDB wipe, retry must NOT
    /// re-run completed reminder removal (or other already-finished steps).
    @MainActor
    func testKeychainOnlyRetrySkipsCompletedReminderRemoval() async throws {
        let scheduler = Auth22RecordingReminderScheduler()
        let setup = try await makeSignedInSetup(scheduler: scheduler)
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        // Finish the separate sign-in reconciliation before measuring deletion and retry.
        await waitForAppModel { scheduler.removalCount == 1 }
        scheduler.resetCount()
        setup.faultStore.failDeletes = true

        setup.model.deleteAllLocalData()
        await waitForAppModel { setup.model.launchDestination == .recoverableError }
        XCTAssertEqual(scheduler.removalCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: setup.audioURL.path))

        setup.faultStore.failDeletes = false
        setup.model.retryRecoverableError()
        await waitForAppModel { setup.model.launchDestination == .splash }

        XCTAssertEqual(
            scheduler.removalCount,
            1,
            "Retry when only Keychain cleanup remained must not repeat completed reminder removal."
        )
    }

    /// 3a. Park one retry and invoke `retryRecoverableError` twice plus
    /// overlapping `signOut`, `signIn`, `activate`, and deep link calls.
    /// Only one cleanup task may own and enter the operation.
    @MainActor
    func testDoubleRetryRunsSingleCleanupOperation() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        setup.faultStore.failDeletes = true

        setup.model.deleteAllLocalData()
        await waitForAppModel { setup.model.launchDestination == .recoverableError }

        let gate = Auth22ParkGate()
        addTeardownBlock { gate.releaseAll() }
        await setup.service.setDeletionCleanupInterception { await gate.park() }
        setup.faultStore.failDeletes = false

        setup.model.retryRecoverableError()
        await gate.waitUntilEntered(count: 1)
        XCTAssertTrue(setup.model.isDeletionCleanupRunning)

        // Competing calls while retry owns the single-flight registration.
        setup.model.retryRecoverableError()
        setup.model.signOut()
        setup.model.signIn(provider: .google)
        setup.model.activate()
        if let url = URL(string: "spc://grounding") {
            setup.model.openDeepLink(url)
        }

        gate.releaseAll()
        await waitForAppModel {
            setup.model.launchDestination == .splash && !setup.model.isDeletionCleanupRunning
        }
        XCTAssertEqual(
            gate.entryCount,
            1,
            "Two rapid retry taps and overlapping calls must execute only one cleanup operation."
        )
        XCTAssertFalse(setup.model.hasPendingLocalDeletionCleanup)
        XCTAssertNil(setup.model.userID)
        await setup.service.setDeletionCleanupInterception(nil)
    }
}

/// Deterministic continuation-based park gate (zero sleeps, supports multiple waiters).
final class Auth22ParkGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entries = 0
    private var released = false
    private var parkWaiters: [CheckedContinuation<Void, Never>] = []
    private var entryWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    var entryCount: Int {
        lock.withLock { entries }
    }

    func park() async {
        let shouldSuspend: Bool = lock.withLock {
            entries += 1
            let ready = entryWaiters.filter { entries >= $0.target }
            entryWaiters.removeAll { entries >= $0.target }
            for waiter in ready {
                waiter.continuation.resume()
            }
            return !released
        }
        guard shouldSuspend else { return }
        await withCheckedContinuation { continuation in
            let resumeNow: Bool = lock.withLock {
                if released {
                    return true
                }
                parkWaiters.append(continuation)
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func waitUntilEntered(count: Int) async {
        let alreadyReached: Bool = lock.withLock { entries >= count }
        if alreadyReached {
            return
        }
        await withCheckedContinuation { continuation in
            let resumeNow: Bool = lock.withLock {
                if entries >= count {
                    return true
                }
                entryWaiters.append((target: count, continuation: continuation))
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func releaseAll() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            released = true
            let all = parkWaiters
            parkWaiters.removeAll()
            return all
        }
        for waiter in pending {
            waiter.resume()
        }
    }
}

/// Fake reminder scheduler with atomic removal counters, fault injection, and a park gate.
final class Auth22RecordingReminderScheduler: ReminderNotificationScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private var storedRemovalCount = 0
    private var storedFailNext = false
    private var storedGate: Auth22ParkGate?

    var removalCount: Int {
        lock.withLock { storedRemovalCount }
    }

    func resetCount() {
        lock.withLock { storedRemovalCount = 0 }
    }

    var failNextRemoval: Bool {
        get { lock.withLock { storedFailNext } }
        set { lock.withLock { storedFailNext = newValue } }
    }

    var parkGate: Auth22ParkGate? {
        get { lock.withLock { storedGate } }
        set { lock.withLock { storedGate = newValue } }
    }

    func authorizationState() async -> ReminderAuthorizationState {
        .authorized
    }

    func requestAuthorization() async throws -> Bool {
        true
    }

    func pendingIdentifiers() async -> [String] {
        let shouldReturnPending = lock.withLock {
            storedFailNext || (storedGate != nil && storedRemovalCount == 0)
        }
        if shouldReturnPending {
            return ["sleepcompanion.sleep.reminder.\(UUID().uuidString.lowercased()).1"]
        }
        return []
    }

    func remove(identifiers _: [String]) async {
        let (gate, count) = lock.withLock { () -> (Auth22ParkGate?, Int) in
            storedRemovalCount += 1
            return (storedGate, storedRemovalCount)
        }
        if let gate, count == 1 {
            await gate.park()
        }
    }

    func add(_: SleepReminderPlan) async throws {}
}
