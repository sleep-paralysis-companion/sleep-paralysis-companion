import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-2.2.1 deterministic regression tests for export removal during local
/// deletion, overlapping export writer fencing, and truthful startup
/// recoverable-error guidance.
///
/// Uses isolated synthetic A/B accounts, temporary GRDB databases, dedicated
/// temporary export directories, fake reminder schedulers, injected file
/// operations, continuation-based gates, and blocked SDK transports.
final class Auth221ExportAndRecoveryTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )

    override func setUp() {
        super.setUp()
        addTeardownBlock { @MainActor in
            UserDefaults.standard.removeObject(forKey: AppModel.localDeletionCleanupPendingKey)
        }
    }

    private func makeTempExportDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spc-auth221-exports-\(UUID().uuidString.lowercased())", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func sessionMaterial(userID: UUID) -> AuthenticationSessionMaterial {
        AuthenticationSessionMaterial(
            userID: userID,
            provider: .google,
            accessToken: Auth01Markers.accessA,
            refreshToken: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
    }

    private func sdkSession(userID: UUID) throws -> Session {
        try Auth01Markers.sdkSession(
            userID: userID,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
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

    private struct SignedInSetup {
        let harness: Auth01Harness
        let faultStore: Auth21FaultSessionStore
        let service: SupabaseOAuthSessionService
        let scheduler: Auth22RecordingReminderScheduler
        let model: AppModel
        let profileID: UUID
        let audioURL: URL
        let exportDirectory: URL
    }

    @MainActor
    private func makeSignedInSetup(exportDirectory: URL? = nil) async throws -> SignedInSetup {
        let resolvedExportDir = exportDirectory ?? makeTempExportDirectory()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let faultStore = Auth21FaultSessionStore(keychain: harness.keychain)
        let scheduler = Auth22RecordingReminderScheduler()
        let service = try SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: faultStore,
            oauthAuthenticator: Auth01PersistenceMirroringAuthenticator(
                storage: harness.sdkStorage,
                storageKey: harness.sdkStorageKey,
                behavior: .success(sdkSession(userID: userA))
            ),
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let snapshot = try await harness.store.resume(session: sessionMaterial(userID: userA))
        try await auth01CompleteOnboarding(
            harness: harness,
            profileID: snapshot.profile.id,
            userID: userA
        )
        try await harness.store.saveCheckIn(
            auth01Sentinel(profileID: snapshot.profile.id),
            userID: userA
        )
        let audioURL = try seedAudioFixture(profileID: snapshot.profile.id)
        let model = makeTestAppModel(
            authService: service,
            store: harness.store,
            reminders: SleepReminderService(scheduler: scheduler),
            structuredExportDirectory: resolvedExportDir
        )
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        await model.activeSignInTask?.value
        return SignedInSetup(
            harness: harness,
            faultStore: faultStore,
            service: service,
            scheduler: scheduler,
            model: model,
            profileID: snapshot.profile.id,
            audioURL: audioURL,
            exportDirectory: resolvedExportDir
        )
    }

    @MainActor
    private func makeRebuiltModel(
        harness: Auth01Harness,
        scheduler: Auth22RecordingReminderScheduler,
        exportDirectory: URL,
        faultStore: Auth21FaultSessionStore? = nil
    ) -> (model: AppModel, store: IntegratedPhase1Store) {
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
            reminders: SleepReminderService(scheduler: scheduler),
            structuredExportDirectory: exportDirectory
        )
        return (model, store)
    }

    @MainActor
    private func resetAfterSignInRefresh(_ scheduler: Auth22RecordingReminderScheduler) async -> Bool {
        // Sign-in publishes Home before its separate reminder refresh finishes.
        await waitForAppModel { scheduler.removalCount > 0 }
        let count = scheduler.removalCount
        guard count == 1 else {
            XCTFail("Expected one sign-in reminder removal, observed \(count).")
            return false
        }
        scheduler.resetCount()
        return true
    }

    /// 1a. Injected throwing removal on an existing protected synthetic ZIP:
    /// no false completion, no session clear, no .splash, no published URL,
    /// `exportsCompleted == false` persisted, then rebuild & retry over the
    /// same fixtures completes cleanly without repeating completed steps.
    @MainActor
    func testExportRemovalFailureKeepsStepPendingThenRetryAfterRebuildCompletes() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        try FileManager.default.createDirectory(at: setup.exportDirectory, withIntermediateDirectories: true)
        let zipURL = setup.exportDirectory.appendingPathComponent("spc-export-synthetic.zip")
        try Data("synthetic-export-zip".utf8).write(to: zipURL)

        let unrelatedSibling = FileManager.default.temporaryDirectory
            .appendingPathComponent("spc-auth221-unrelated-\(UUID().uuidString).txt")
        try Data("keep-me".utf8).write(to: unrelatedSibling)
        addTeardownBlock { try? FileManager.default.removeItem(at: unrelatedSibling) }

        await setup.harness.store.setExportFileOperations(StructuredExportFileOperations(
            contentsOfDirectory: StructuredExportFileOperations.live.contentsOfDirectory,
            removeItem: { url in
                if url.pathExtension == "zip" {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try StructuredExportFileOperations.live.removeItem(url)
            },
            fileExists: StructuredExportFileOperations.live.fileExists
        ))

        guard await resetAfterSignInRefresh(setup.scheduler) else { return }
        setup.model.deleteAllLocalData()
        await waitForAppModel {
            setup.model.launchDestination == .recoverableError && !setup.model.isDeletionCleanupRunning
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: zipURL.path))
        XCTAssertNil(setup.model.exportURL)
        XCTAssertEqual(try setup.harness.sessionStore.readIdentity()?.userID, userA)
        let record = try XCTUnwrap(setup.harness.sessionStore.readDeletionCleanupState())
        XCTAssertTrue(record.progress.remindersCompleted)
        XCTAssertTrue(record.progress.audioCompleted)
        XCTAssertFalse(record.progress.exportsCompleted)
        XCTAssertFalse(record.progress.databaseCompleted)
        XCTAssertFalse(record.progress.sessionCompleted)
        XCTAssertEqual(setup.model.recoverableErrorPresentation.title, "Local deletion is unfinished")
        XCTAssertEqual(setup.model.recoverableErrorPresentation.actionTitle, "Try again")
        XCTAssertEqual(setup.scheduler.removalCount, 1)
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: setup.harness.namespace))
        let survivingProfile = try await probe.profile(id: setup.profileID)
        XCTAssertNotNil(survivingProfile)

        // Rebuild model, service, and store over the SAME fixtures without the fault.
        let rebuilt = makeRebuiltModel(
            harness: setup.harness,
            scheduler: setup.scheduler,
            exportDirectory: setup.exportDirectory
        )
        rebuilt.model.activate()
        await waitForAppModel { rebuilt.model.launchDestination == .recoverableError }
        XCTAssertTrue(FileManager.default.fileExists(atPath: zipURL.path))

        rebuilt.model.retryRecoverableError()
        await waitForAppModel { rebuilt.model.launchDestination == .splash }

        XCTAssertFalse(FileManager.default.fileExists(atPath: zipURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: setup.exportDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedSibling.path))
        XCTAssertNil(try setup.harness.sessionStore.readIdentity())
        XCTAssertNil(try setup.harness.sessionStore.readDeletionCleanupState())
        XCTAssertFalse(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))
        XCTAssertEqual(
            setup.scheduler.removalCount,
            1,
            "Completed reminder removal must not repeat on export retry."
        )
        let removedProfile = try await probe.profile(id: setup.profileID)
        XCTAssertNil(removedProfile)
    }

    /// 1b. Locked/unreadable export directory fails closed instead of treating
    /// inability to list entries as "already absent".
    @MainActor
    func testLockedUnreadableExportDirectoryFailsClosed() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        try FileManager.default.createDirectory(at: setup.exportDirectory, withIntermediateDirectories: true)
        let zipURL = setup.exportDirectory.appendingPathComponent("spc-export-locked.zip")
        try Data("synthetic-export-zip".utf8).write(to: zipURL)

        await setup.harness.store.setExportFileOperations(StructuredExportFileOperations(
            contentsOfDirectory: { _ in throw CocoaError(.fileReadNoPermission) },
            removeItem: StructuredExportFileOperations.live.removeItem,
            fileExists: { _ in false }
        ))

        setup.model.deleteAllLocalData()
        await waitForAppModel {
            setup.model.launchDestination == .recoverableError && !setup.model.isDeletionCleanupRunning
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: zipURL.path))
        let record = try XCTUnwrap(setup.harness.sessionStore.readDeletionCleanupState())
        XCTAssertFalse(record.progress.exportsCompleted)
        XCTAssertFalse(record.progress.databaseCompleted)
        XCTAssertEqual(try setup.harness.sessionStore.readIdentity()?.userID, userA)
    }

    /// 1c. Already-absent export directory is idempotent success.
    @MainActor
    func testAlreadyAbsentExportDirectoryCompletesIdempotently() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: setup.exportDirectory.path))

        setup.model.deleteAllLocalData()
        await waitForAppModel { setup.model.launchDestination == .splash }
        XCTAssertNil(try setup.harness.sessionStore.readIdentity())
        XCTAssertNil(try setup.harness.sessionStore.readDeletionCleanupState())
    }

    /// 1d. Interruption after actual ZIP removal before writing progress:
    /// retry sees verified absence, advances durably, and skips completed steps.
    @MainActor
    func testInterruptionAfterExportRemovalBeforeProgressWriteRecoversIdempotently() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        try FileManager.default.createDirectory(at: setup.exportDirectory, withIntermediateDirectories: true)
        let zipURL = setup.exportDirectory.appendingPathComponent("spc-export-interrupted.zip")
        try Data("synthetic-export-zip".utf8).write(to: zipURL)
        guard await resetAfterSignInRefresh(setup.scheduler) else { return }

        let removedOnce = NSLockBox(false)
        let faultStore = setup.faultStore
        await setup.harness.store.setExportFileOperations(StructuredExportFileOperations(
            contentsOfDirectory: StructuredExportFileOperations.live.contentsOfDirectory,
            removeItem: { url in
                try StructuredExportFileOperations.live.removeItem(url)
                if url.standardizedFileURL == setup.exportDirectory.standardizedFileURL,
                   !removedOnce.value
                {
                    removedOnce.value = true
                    faultStore.failCleanupWrites = true
                }
            },
            fileExists: StructuredExportFileOperations.live.fileExists
        ))

        setup.model.deleteAllLocalData()
        await waitForAppModel {
            setup.model.launchDestination == .recoverableError && !setup.model.isDeletionCleanupRunning
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: zipURL.path))
        let record = try XCTUnwrap(setup.harness.sessionStore.readDeletionCleanupState())
        XCTAssertTrue(record.progress.remindersCompleted)
        XCTAssertTrue(record.progress.audioCompleted)
        XCTAssertFalse(record.progress.exportsCompleted)
        XCTAssertEqual(setup.scheduler.removalCount, 1)

        faultStore.failCleanupWrites = false
        setup.model.retryRecoverableError()
        await waitForAppModel { setup.model.launchDestination == .splash }
        XCTAssertEqual(setup.scheduler.removalCount, 1)
        XCTAssertNil(try setup.harness.sessionStore.readDeletionCleanupState())
    }

    /// 1e. In-flight export raced with deletion and a second creation attempt
    /// during cleanup: no late file or share URL survives reported success.
    @MainActor
    func testInFlightExportAndOverlappingCreateCannotSurviveDeletion() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        let exportGate = Auth22ParkGate()
        addTeardownBlock { exportGate.releaseAll() }
        await setup.harness.store.setExportInterception { await exportGate.park() }

        setup.model.createStructuredExport()
        await exportGate.waitUntilEntered(count: 1)

        setup.model.deleteAllLocalData()
        // Second creation attempt while deletion is running must be rejected.
        setup.model.createStructuredExport()

        exportGate.releaseAll()
        await waitForAppModel {
            setup.model.launchDestination == .splash && !setup.model.isDeletionCleanupRunning
        }

        XCTAssertNil(setup.model.exportURL)
        XCTAssertEqual(exportGate.entryCount, 1, "Second create during deletion must be fenced.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: setup.exportDirectory.path))
        await setup.harness.store.setExportInterception(nil)
    }

    /// 1f. Ordinary sign-out drains an in-flight export so no late URL or file
    /// survives logout.
    @MainActor
    func testSignOutDrainsInFlightExportWithoutPublishingLateURL() async throws {
        let setup = try await makeSignedInSetup()
        addTeardownBlock { self.removeAudioFixture(profileID: setup.profileID) }
        let exportGate = Auth22ParkGate()
        addTeardownBlock { exportGate.releaseAll() }
        await setup.harness.store.setExportInterception { await exportGate.park() }

        setup.model.createStructuredExport()
        await exportGate.waitUntilEntered(count: 1)

        // Match Auth01DIntegratedRecoveryTests: remove the SDK session so
        // blocked-transport offline sign-out doesn't short-circuit before
        // `cleanupAllStructuredExports()`.
        try setup.harness.sdkStorage.remove(key: setup.harness.sdkStorageKey)
        setup.model.signOut()
        exportGate.releaseAll()
        await waitForAppModel { setup.model.launchDestination == .authentication }

        XCTAssertNil(setup.model.exportURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: setup.exportDirectory.path))
        await setup.harness.store.setExportInterception(nil)
    }

    /// 1h. Remote-first account deletion shares `removeAllStructuredExports`
    /// and reports recoverable `localCleanupFailed` when export removal fails.
    @MainActor
    func testRemoteAccountDeletionPropagatesExportRemovalFailure() async throws {
        let exportDirectory = makeTempExportDirectory()
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        let zipURL = exportDirectory.appendingPathComponent("spc-export-remote-del.zip")
        try Data("synthetic-export-zip".utf8).write(to: zipURL)

        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let snapshot = try await harness.store.resume(session: sessionMaterial(userID: userA))
        try await auth01CompleteOnboarding(harness: harness, profileID: snapshot.profile.id, userID: userA)
        let audioURL = try seedAudioFixture(profileID: snapshot.profile.id)
        addTeardownBlock { self.removeAudioFixture(profileID: snapshot.profile.id) }
        await harness.store.setExportFileOperations(StructuredExportFileOperations(
            contentsOfDirectory: StructuredExportFileOperations.live.contentsOfDirectory,
            removeItem: { url in
                if url.pathExtension == "zip" {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try StructuredExportFileOperations.live.removeItem(url)
            },
            fileExists: StructuredExportFileOperations.live.fileExists
        ))

        let reauthService = Auth221ReauthOAuthService(material: sessionMaterial(userID: userA), now: Date())
        let gateway = Auth221SucceedingDeletionGateway()
        let model = makeTestAppModel(
            authService: reauthService,
            store: harness.store,
            accountDeletionGateway: gateway,
            structuredExportDirectory: exportDirectory
        )
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }

        model.deleteRemoteAccount()
        await waitForAppModel {
            if case .failedRecoverable = model.accountDeletionState {
                return true
            }
            return false
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: zipURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertEqual(
            model.feedbackMessage,
            "The account was deleted remotely, but local cleanup did not finish. " +
                "Retry to complete local cleanup."
        )
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let survivingProfile = try await probe.profile(id: snapshot.profile.id)
        XCTAssertNotNil(survivingProfile, "DB must stay intact until export removal succeeds.")
    }

    /// 1g. Authorized area boundary: `removeAll(in:)` refuses paths outside
    /// `temporaryDirectory` and refuses `temporaryDirectory` itself.
    func testRemoveAllRefusesPathsOutsideAuthorizedTempArea() throws {
        let service = LocalExportService(
            clock: FixedClock(value: fixedNow),
            identifier: FixedIdentifierGenerator(value: UUID()),
            protection: RecordingProtection()
        )
        XCTAssertThrowsError(try service.removeAll(in: FileManager.default.temporaryDirectory)) { error in
            XCTAssertEqual(error as? ExportError, .cleanupFailed)
        }
        let documents = try FileManager.default.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let outside = documents.appendingPathComponent("spc-auth221-outside-\(UUID().uuidString)", isDirectory: true)
        XCTAssertThrowsError(try service.removeAll(in: outside)) { error in
            XCTAssertEqual(error as? ExportError, .cleanupFailed)
        }
    }

    /// 2a. Locked startup without a pending deletion keeps the exact unlock
    /// instruction in `recoverableErrorPresentation` and retries cleanly.
    @MainActor
    func testLockedStartupWithoutPendingDeletionShowsUnlockGuidanceAndRetries() async throws {
        let authenticator = ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled))
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let session = sessionMaterial(userID: userA)
        let profile = try await harness.store.resume(session: session).profile
        try await harness.store.saveDraft(QuestionnaireDraft(
            id: UUID(),
            profileID: profile.id,
            accountUserID: userA,
            episodeFrequency: .weekly,
            postEpisodeFeeling: nil,
            calmingPersonContext: nil,
            createdAt: fixedNow,
            updatedAt: fixedNow
        ))
        let faultStore = Auth21FaultSessionStore(keychain: harness.keychain)
        try faultStore.writeIdentity(AuthenticationIdentityRecord(session: session))
        faultStore.failReads = true
        let authService = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: faultStore,
            oauthAuthenticator: authenticator,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let model = makeTestAppModel(
            authService: authService,
            store: harness.store,
            structuredExportDirectory: makeTempExportDirectory()
        )

        model.activate()
        await waitForAppModel { model.launchDestination == .recoverableError }

        XCTAssertFalse(model.hasPendingLocalDeletionCleanup)
        XCTAssertNil(model.deletionCleanupFailure)
        XCTAssertEqual(model.startupRecoveryKind, .sessionLocked)
        XCTAssertEqual(
            model.feedbackMessage,
            "Your protected session is temporarily locked. Unlock your device and tap Try again."
        )
        let presentation = model.recoverableErrorPresentation
        XCTAssertEqual(presentation.title, "Protected session is locked")
        XCTAssertEqual(
            presentation.message,
            "Your protected session is temporarily locked. Unlock your device and tap Try again."
        )
        XCTAssertEqual(presentation.actionTitle, "Try again")
        XCTAssertFalse(presentation.isBusy)
        XCTAssertNil(model.profileID)

        faultStore.failReads = false
        model.retryRecoverableError()
        await waitForAppModel { model.launchDestination == .question(.postEpisodeFeeling) }
        XCTAssertEqual(model.profileID, profile.id)
        XCTAssertEqual(model.userID, userA)
        XCTAssertNil(model.startupRecoveryKind)
    }

    /// 2b. Locked cleanup-record read with NO pending marker uses neutral
    /// storage copy that does not imply a deletion exists, and ordinary unlock
    /// retry rechecks protected state before restoration.
    @MainActor
    func testLockedCleanupRecordReadWithoutMarkerShowsNeutralCopyAndRechecksOnRetry() async {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let faultStore = Auth21FaultSessionStore(keychain: harness.keychain)
        faultStore.failCleanupReads = true
        let service = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: faultStore,
            oauthAuthenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let model = makeTestAppModel(
            authService: service,
            store: harness.store,
            structuredExportDirectory: makeTempExportDirectory()
        )

        model.activate()
        await waitForAppModel { model.launchDestination == .recoverableError }

        XCTAssertFalse(model.hasPendingLocalDeletionCleanup)
        XCTAssertNil(model.deletionCleanupFailure)
        XCTAssertEqual(model.startupRecoveryKind, .storageReadUnavailable)
        let presentation = model.recoverableErrorPresentation
        XCTAssertEqual(presentation.title, "Device storage is locked")
        XCTAssertFalse(presentation.message.localizedCaseInsensitiveContains("deletion"))
        XCTAssertTrue(presentation.message.contains("account state could not be checked"))
        XCTAssertEqual(presentation.actionTitle, "Try again")

        // Retry after unlock rechecks protected state and reaches Splash.
        faultStore.failCleanupReads = false
        model.retryRecoverableError()
        await waitForAppModel { model.launchDestination == .splash }
        XCTAssertNil(model.startupRecoveryKind)
    }

    /// 2c. Ordinary database/local-data open failure preserves DB-open guidance.
    @MainActor
    func testOrdinaryDatabaseFailureShowsLocalDataGuidance() async throws {
        let namespace = "auth221-corrupt-\(UUID().uuidString)"
        let url = try LocalStoreLocation(namespace: namespace).databaseURL()
        let damaged = Data(repeating: 0xAB, count: 4096)
        try damaged.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let model = makeTestAppModel(
            authService: ScriptedOAuthSessionService(restoreResult: .fresh(sessionMaterial(userID: userA))),
            store: makeTestPhase1Store(namespace: namespace),
            structuredExportDirectory: makeTempExportDirectory()
        )

        model.activate()
        await waitForAppModel { model.launchDestination == .recoverableError }

        XCTAssertFalse(model.hasPendingLocalDeletionCleanup)
        XCTAssertEqual(model.startupRecoveryKind, .localDataUnavailable)
        let presentation = model.recoverableErrorPresentation
        XCTAssertEqual(presentation.title, "Local data needs attention")
        XCTAssertEqual(presentation.message, "Your protected local data could not be opened. Nothing was replaced.")
        XCTAssertEqual(presentation.actionTitle, "Try again")
        XCTAssertNil(model.profileID)
        XCTAssertEqual(try Data(contentsOf: url), damaged)
    }

    /// 2d. Locked cleanup-record read WITH a legacy Boolean marker shows
    /// locked marker copy, then transitions to unverified legacy marker with
    /// no unsafe retry once unlocked with no Keychain record.
    @MainActor
    func testLockedReadWithLegacyMarkerTransitionsToUnverifiedNoRetry() async {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let faultStore = Auth21FaultSessionStore(keychain: harness.keychain)
        faultStore.failCleanupReads = true
        UserDefaults.standard.set(true, forKey: AppModel.localDeletionCleanupPendingKey)
        let service = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: faultStore,
            oauthAuthenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let model = makeTestAppModel(
            authService: service,
            store: harness.store,
            structuredExportDirectory: makeTempExportDirectory()
        )

        model.activate()
        await waitForAppModel { model.launchDestination == .recoverableError }

        XCTAssertTrue(model.hasPendingLocalDeletionCleanup)
        XCTAssertEqual(model.deletionCleanupFailure, .storageLocked)
        XCTAssertTrue(model.recoverableErrorPresentation.message.contains("earlier cleanup marker"))
        XCTAssertEqual(model.recoverableErrorPresentation.actionTitle, "Try again")

        faultStore.failCleanupReads = false
        model.retryRecoverableError()
        await waitForAppModel {
            !model.isDeletionCleanupRunning && model.deletionCleanupFailure == .unverifiedLegacyMarker
        }
        XCTAssertNil(model.recoverableErrorPresentation.actionTitle)
    }
}

private final class NSLockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class Auth221ReauthOAuthService: OAuthSessionServicing, @unchecked Sendable {
    let isConfigured = true
    private let material: AuthenticationSessionMaterial
    private let now: Date

    init(material: AuthenticationSessionMaterial, now: Date) {
        self.material = material
        self.now = now
    }

    func restore() async throws -> SessionRestoreResult? {
        .fresh(material)
    }

    func signIn(provider _: AuthenticationProvider) async throws -> AuthenticationSessionMaterial {
        material
    }

    func acceptSignIn(_: AuthenticationSessionMaterial) async throws {}
    func withdrawAcceptedSignInIfCurrentMatches(_: AuthenticationSessionMaterial) async throws {}
    var currentSDKOwnerID: UUID? {
        material.userID
    }

    func recordSignInSucceeded() {}
    func signOut() async throws {}

    func reauthenticateForDeletion() async throws -> ReauthenticatedSession {
        ReauthenticatedSession(
            session: material,
            proof: RecentReauthentication(
                userID: material.userID,
                provider: material.provider,
                authenticatedAt: now
            )
        )
    }
}

private actor Auth221SucceedingDeletionGateway: AccountDeletionGateway {
    func deleteAccount(requestID _: UUID, accessToken _: String, retryToken _: String?) async throws -> String? {
        nil
    }
}
