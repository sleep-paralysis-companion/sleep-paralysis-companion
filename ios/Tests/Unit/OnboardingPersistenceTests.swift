import AlarmKit
import AVFoundation
import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class OnboardingPersistenceTests: XCTestCase {
    @MainActor
    func testOnboardingWakeTimeAndWeekdaysSurviveRelaunch() async throws {
        let namespace = "b51q-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        let session = AuthenticationSessionMaterial(
            userID: UUID(),
            provider: .apple,
            accessToken: "access-token",
            refreshToken: "refresh-token",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let auth = ScriptedOAuthSessionService(result: .success(session), restoreResult: .fresh(session))
        let wakeAlarms = WakeAlarmService(scheduler: OnboardingWakeScheduler())
        let model = makeTestAppModel(
            authService: auth,
            store: makeTestPhase1Store(namespace: namespace),
            wakeAlarms: wakeAlarms,
            subscriptionService: MockSubscriptionService(initialStatus: .active)
        )
        try await startOnboarding(model)
        model.answer(frequency: .weekly)
        try await waitUntil { model.launchDestination == .question(.postEpisodeFeeling) }
        model.answer(feeling: .awakeScared)
        try await waitUntil { model.launchDestination == .question(.calmingPersonContext) }
        model.answer(context: .alone)
        try await waitUntil { model.launchDestination == .personalAudio }
        model.continueFromAudioSetup()
        model.continueFromRecommendedSetup()
        let chosen = SleepSchedule(
            sleepHour: 22,
            sleepMinute: 30,
            wakeHour: 0,
            wakeMinute: 5,
            weekdaysMask: 0b1000000,
            reminderLeadMinutes: 15,
            isEnabled: true,
            wakeReminderLeadMinutes: 15
        )
        model.saveSleepSchedule(chosen, requestPermission: false)
        try await waitUntil { model.launchDestination == .home }
        let profileID = try XCTUnwrap(model.profileID)
        let savedID = try XCTUnwrap(model.alarmSchedules.first?.id)
        let db = try LocalDatabase(path: location.databaseURL().path)
        let rows = try await db.alarmSchedules(profileID: profileID)
        let row = try XCTUnwrap(rows.first)
        let legacyRows = try await db.alarms(profileID: profileID)
        let legacy = try XCTUnwrap(legacyRows.first)
        XCTAssertEqual(row.id, savedID)
        XCTAssertEqual(legacy.id, savedID)
        XCTAssertEqual(row.revision, legacy.revision)
        XCTAssertEqual(row.bedtimeHour, 22)
        XCTAssertEqual(row.bedtimeMinute, 30)
        XCTAssertEqual(row.wakeHour, chosen.wakeHour)
        XCTAssertEqual(row.wakeMinute, chosen.wakeMinute)
        XCTAssertEqual(row.weekdaysMask, chosen.weekdaysMask)
        XCTAssertEqual(row.wakeReminderLeadMinutes, 15)
        XCTAssertTrue(row.isEnabled)
        XCTAssertEqual(legacy.localHour, chosen.wakeHour)
        XCTAssertEqual(legacy.localMinute, chosen.wakeMinute)
        XCTAssertEqual(legacy.weekdaysMask, chosen.weekdaysMask)
        XCTAssertTrue(legacy.enabledIntent)
        let operations = try await db.operations(profileID: profileID)
        let operation = try XCTUnwrap(operations.first { $0.entityType == .alarm && $0.entityID == savedID })
        let payload = try await LocalDatabaseOutboundPayloadProvider(database: db).payload(
            for: operation, authenticatedUserID: session.userID
        )
        guard case let .alarm(dto) = payload else { return XCTFail("Expected alarm projection") }
        XCTAssertEqual(dto.id, savedID)
        XCTAssertEqual(dto.revision, row.revision)
        XCTAssertEqual(dto.localHour, chosen.wakeHour)
        XCTAssertEqual(dto.localMinute, chosen.wakeMinute)
        XCTAssertEqual(dto.weekdaysMask, chosen.weekdaysMask)
        XCTAssertEqual(dto.prewakeLeadMinutes, 15)
        XCTAssertEqual(dto.enabledIntent, chosen.isEnabled)
        let plans = WakeAlarmPlanner.plans(for: row)
        XCTAssertEqual(plans.map(\.role), [.gentleAudio, .finalWake])
        XCTAssertEqual(plans[0].hour, 23)
        XCTAssertEqual(plans[0].minute, 50)
        XCTAssertEqual(plans[0].weekdays, [7])
        XCTAssertEqual(plans[1].hour, 0)
        XCTAssertEqual(plans[1].minute, 5)
        XCTAssertEqual(plans[1].weekdays, [1])
        XCTAssertEqual(plans.map(\.scheduleID), [savedID, savedID])
        let relaunched = makeTestAppModel(
            authService: auth,
            store: makeTestPhase1Store(namespace: namespace),
            wakeAlarms: WakeAlarmService(scheduler: OnboardingWakeScheduler()),
            subscriptionService: MockSubscriptionService(initialStatus: .active)
        )
        relaunched.activate()
        try await waitUntil { relaunched.launchDestination == .home }
        XCTAssertEqual(relaunched.sleepSchedule, chosen)
        XCTAssertEqual(relaunched.alarmSchedules.first?.id, savedID)
        XCTAssertEqual(relaunched.alarmSchedules.first?.wakeHour, chosen.wakeHour)
        XCTAssertEqual(relaunched.alarmSchedules.first?.wakeMinute, chosen.wakeMinute)
        XCTAssertEqual(relaunched.alarmSchedules.first?.weekdaysMask, chosen.weekdaysMask)
    }

    func testAtomicGuestCreationStoresOnlyProfileAndIsIdempotent() async throws {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        let input = Phase1CFixture.profile()

        let first = try await database.createGuestProfileIfAbsent(input)
        let secondInput = OnboardingProfile(
            localProfileID: UUID(),
            profileCreatedAt: Phase1CFixture.now.addingTimeInterval(60),
            productNoticeVersion: "different",
            productNoticeSeenAt: Phase1CFixture.now.addingTimeInterval(60),
            onboardingCompletedAt: Phase1CFixture.now.addingTimeInterval(60)
        )
        let second = try await database.createGuestProfileIfAbsent(secondInput)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.id, Phase1CFixture.profileID)
        XCTAssertEqual(first.ownership, .guestLocal)
        XCTAssertNil(first.accountUserID)
        XCTAssertEqual(first.accountLinkState, .localOnly)
        let settings = try await database.settings(profileID: first.id)
        XCTAssertNil(settings)
    }

    func testFailedGuestCreationLeavesNoPartialProfile() async throws {
        let database = try LocalDatabase(
            path: temporaryDatabasePath(),
            writeFault: FailingLocalWrite()
        )

        await XCTAssertThrowsErrorAsync {
            _ = try await database.createGuestProfileIfAbsent(Phase1CFixture.profile())
        }

        let profile = try await database.activeProfile()
        XCTAssertNil(profile)
    }

    func testInvalidIncompleteCreationLeavesNoProfile() async throws {
        let database = try LocalDatabase(path: temporaryDatabasePath())

        await XCTAssertThrowsErrorAsync {
            _ = try await database.createGuestProfileIfAbsent(
                Phase1CFixture.profile(completed: false)
            )
        }

        let profile = try await database.activeProfile()
        XCTAssertNil(profile)
    }

    func testSupersededNoticeUpdatesExistingProfileWithoutChangingIdentity() async throws {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        let old = Phase1CFixture.profile(noticeVersion: "old")
        _ = try await database.createGuestProfileIfAbsent(old)
        let seenAt = Phase1CFixture.now.addingTimeInterval(60)

        let updated = try await database.markProductNoticeSeen(
            version: ProductNotice.currentVersion,
            seenAt: seenAt
        )

        XCTAssertEqual(updated.id, old.localProfileID)
        XCTAssertEqual(updated.createdAt, old.profileCreatedAt)
        XCTAssertEqual(updated.onboardingCompletedAt, old.onboardingCompletedAt)
        XCTAssertEqual(updated.productNoticeVersion, ProductNotice.currentVersion)
        XCTAssertEqual(updated.productNoticeSeenAt, seenAt)
    }

    func testInterruptedLegacyProfileRoutesAsIncompleteUntilExplicitCompletion() async throws {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        let partial = LocalProfile(
            id: Phase1CFixture.profileID,
            createdAt: Phase1CFixture.now,
            onboardingCompletedAt: nil,
            productNoticeVersion: ProductNotice.currentVersion,
            productNoticeSeenAt: Phase1CFixture.now,
            ownership: .guestLocal,
            accountUserID: nil,
            accountLinkState: .localOnly
        )
        try await database.saveProfile(partial)

        let stored = try await database.activeProfile()

        XCTAssertNil(stored?.onboardingCompletedAt)
        XCTAssertEqual(stored?.id, Phase1CFixture.profileID)
    }

    @MainActor
    func testOnboardingImportsPlayableLocalVoiceAndRejectsDamagedCopy() async throws {
        let namespace = "voice-setup-\(UUID().uuidString)"
        let session = Phase1BFixture.session(userID: UUID())
        let auth = ScriptedOAuthSessionService(result: .success(session), restoreResult: .fresh(session))
        let store = makeTestPhase1Store(namespace: namespace)
        let model = makeTestAppModel(authService: auth, store: store)
        try await startOnboarding(model)
        model.answer(frequency: .rarely)
        try await waitUntil { model.launchDestination == .question(.postEpisodeFeeling) }
        model.answer(feeling: .shakeItOff)
        try await waitUntil { model.launchDestination == .question(.calmingPersonContext) }
        model.answer(context: .alone)
        try await waitUntil { model.launchDestination == .personalAudio }

        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString) voice.M4A")
        defer { try? FileManager.default.removeItem(at: source) }
        let file = try AVAudioFile(forWriting: source, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44100))
        buffer.frameLength = buffer.frameCapacity
        try file.write(from: buffer)
        file.close()

        model.importAudio(from: source)
        try await waitUntil { !model.personalClips.isEmpty || model.feedbackMessage != nil }
        XCTAssertNil(model.feedbackMessage)
        let clip = try XCTUnwrap(model.personalClips.first)
        XCTAssertEqual(clip.storageFormat, .m4a)
        XCTAssertEqual(clip.profileID, model.profileID)
        XCTAssertEqual(clip.source, .imported)
        let files = PersonalAudioFileStore()
        let saved = try await files.existingURL(for: clip)
        XCTAssertEqual(saved.lastPathComponent, "\(clip.id.uuidString).m4a")
        XCTAssertEqual(try Data(contentsOf: source), try Data(contentsOf: saved))
        XCTAssertGreaterThan(try AVAudioPlayer(contentsOf: saved).duration, 0)

        try Data([0, 1, 2]).write(to: source)
        model.importAudio(from: source)
        try await waitUntil { model.feedbackMessage != nil }
        let message = PersonalAudioImportError.message(for: PersonalAudioImportError.invalidAudio)
        XCTAssertEqual(model.feedbackMessage, message)
        let snapshot = try await store.resume(session: session)
        XCTAssertEqual(snapshot.clips.map(\.id), [clip.id])
        XCTAssertEqual(model.launchDestination, .personalAudio)
        try await files.delete(clip)
    }

    @MainActor
    func testInterruptedPlanResumesUntilExplicitSkipEvenAfterImpression() async throws {
        let namespace = "interrupted-plan-\(UUID().uuidString)"
        let session = Phase1BFixture.session(userID: UUID())
        let auth = ScriptedOAuthSessionService(result: .success(session), restoreResult: .fresh(session))
        let store = makeTestPhase1Store(namespace: namespace)
        let model = makeTestAppModel(authService: auth, store: store)
        try await startOnboarding(model)
        model.answer(frequency: .rarely)
        try await waitUntil { model.launchDestination == .question(.postEpisodeFeeling) }
        model.answer(feeling: .shakeItOff)
        try await waitUntil { model.launchDestination == .question(.calmingPersonContext) }
        model.answer(context: .alone)
        try await waitUntil { model.launchDestination == .personalAudio }
        model.continueFromAudioSetup()
        model.continueFromRecommendedSetup()
        model.saveSleepSchedule(.defaultValue, requestPermission: true)
        model.saveSleepSchedule(.defaultValue, requestPermission: true)
        try await waitUntil { model.launchDestination == .chooseYourPlan }
        XCTAssertFalse(model.hasPresentedOnboardingPaywall)

        let id = try XCTUnwrap(model.profileID)
        do {
            try await store.completeOnboardingPlan(profileID: id, userID: UUID())
            XCTFail("A different account must not be able to acknowledge this plan")
        } catch {}
        let snapshot = try await store.resume(session: session)
        XCTAssertEqual(snapshot.schedules.count, 1)
        XCTAssertEqual(snapshot.pendingOnboardingPlan, .showThenRequestReminders)
        XCTAssertNotNil(snapshot.profile.onboardingCompletedAt)

        // Killed after the save but before SwiftUI attached the plan.
        let beforeAppearance = makeTestAppModel(authService: auth, store: makeTestPhase1Store(namespace: namespace))
        beforeAppearance.activate()
        try await waitUntil { beforeAppearance.launchDestination == .chooseYourPlan }
        XCTAssertFalse(beforeAppearance.hasPresentedOnboardingPaywall)
        beforeAppearance.onboardingPlanAppeared()
        XCTAssertTrue(beforeAppearance.hasPresentedOnboardingPaywall)

        // Interrupted after seeing the plan. The impression is not a dismissal.
        let afterAppearance = makeTestAppModel(authService: auth, store: makeTestPhase1Store(namespace: namespace))
        afterAppearance.activate()
        try await waitUntil { afterAppearance.launchDestination == .chooseYourPlan }
        XCTAssertTrue(afterAppearance.hasPresentedOnboardingPaywall)
        afterAppearance.skipOnboardingPlan()
        try await waitUntil { afterAppearance.launchDestination == .home }
        let afterSkip = try await store.resume(session: session)
        XCTAssertEqual(afterSkip.pendingOnboardingPlan, .none)
    }

    @MainActor
    func testSameSessionDisplayNameUpdatePreservesOnboardingCompletionAndRelaunchesHome() async throws {
        let namespace = "b2-1-repro-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }

        let userID = UUID()
        let session = AuthenticationSessionMaterial(
            userID: userID,
            provider: .apple,
            accessToken: "access-token",
            refreshToken: "refresh-token",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let auth = ScriptedOAuthSessionService(
            result: .success(session),
            restoreResult: .fresh(session)
        )
        let store = makeTestPhase1Store(namespace: namespace)
        let model = makeTestAppModel(authService: auth, store: store)

        try await startOnboarding(model)

        model.answer(frequency: .rarely)
        try await waitUntil { model.launchDestination == .question(.postEpisodeFeeling) }
        model.answer(feeling: .shakeItOff)
        try await waitUntil { model.launchDestination == .question(.calmingPersonContext) }
        model.answer(context: .alone)
        try await waitUntil { model.launchDestination == .personalAudio }

        model.continueFromAudioSetup()
        model.setLaunchDestinationForTesting(.sleepSchedule)
        model.saveSleepSchedule(SleepSchedule.defaultValue, requestPermission: false)
        try await waitUntil { model.launchDestination == .chooseYourPlan }

        model.skipOnboardingPlan()
        try await waitUntil { model.launchDestination == .home }
        XCTAssertEqual(model.launchDestination, .home)

        let profileID = try XCTUnwrap(model.profileID)
        let dbBefore = try LocalDatabase(path: location.databaseURL().path)
        let persistedBefore = try await dbBefore.profile(id: profileID)
        XCTAssertNotNil(
            persistedBefore?.onboardingCompletedAt,
            "SQLite should have onboardingCompletedAt after schedule save"
        )

        model.updateDisplayName("QA Free")
        try await waitUntil { model.profile?.displayName == "QA Free" }

        let persistedAfter = try await dbBefore.profile(id: profileID)
        XCTAssertEqual(persistedAfter?.displayName, "QA Free")
        XCTAssertNotNil(
            persistedAfter?.onboardingCompletedAt,
            "Updating display name must preserve onboardingCompletedAt in SQLite"
        )
        XCTAssertNotNil(model.profile?.onboardingCompletedAt, "AppModel.profile must retain onboardingCompletedAt")

        let relaunched = makeTestAppModel(authService: auth, store: makeTestPhase1Store(namespace: namespace))
        relaunched.activate()
        try await waitUntil { relaunched.profileID != nil && relaunched.launchDestination != .loading }
        XCTAssertEqual(relaunched.launchDestination, .home)
        XCTAssertEqual(relaunched.profile?.displayName, "QA Free")
        XCTAssertNotNil(relaunched.profile?.onboardingCompletedAt)

        // Subsequent edit increments revision, queues sync upsert, and preserves completion timestamp
        let completionBeforeSecondEdit = try XCTUnwrap(relaunched.profile?.onboardingCompletedAt)
        let revisionBeforeSecondEdit = try XCTUnwrap(relaunched.profile?.revision)
        relaunched.updateDisplayName("QA Free Updated")
        try await waitUntil { relaunched.profile?.displayName == "QA Free Updated" }

        XCTAssertEqual(relaunched.profile?.revision, revisionBeforeSecondEdit + 1)
        XCTAssertEqual(relaunched.profile?.onboardingCompletedAt, completionBeforeSecondEdit)
        let pendingOps = try await dbBefore.operations(profileID: profileID)
        XCTAssertTrue(pendingOps.contains { op in
            op.entityType == .profile &&
                op.entityID == profileID &&
                op.localRevision == revisionBeforeSecondEdit + 1
        })
    }

    @MainActor
    func testEntitledOnboardingAndDisplayNameEditRelaunchesHomeWithoutPaywall() async throws {
        let namespace = "b2-1-entitled-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }

        let userID = UUID()
        let session = AuthenticationSessionMaterial(
            userID: userID,
            provider: .apple,
            accessToken: "access-token",
            refreshToken: "refresh-token",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let auth = ScriptedOAuthSessionService(
            result: .success(session),
            restoreResult: .fresh(session)
        )
        let subscription = MockSubscriptionService(initialStatus: .active)
        let model = makeTestAppModel(
            authService: auth,
            store: makeTestPhase1Store(namespace: namespace),
            subscriptionService: subscription
        )

        try await startOnboarding(model)
        model.answer(frequency: .weekly)
        try await waitUntil { model.launchDestination == .question(.postEpisodeFeeling) }
        model.answer(feeling: .awakeScared)
        try await waitUntil { model.launchDestination == .question(.calmingPersonContext) }
        model.answer(context: .alone)
        try await waitUntil { model.launchDestination == .personalAudio }

        model.setLaunchDestinationForTesting(.sleepSchedule)
        model.saveSleepSchedule(SleepSchedule.defaultValue, requestPermission: false)
        try await waitUntil { model.launchDestination == .home }

        model.updateDisplayName("QA Entitled")
        try await waitUntil { model.profile?.displayName == "QA Entitled" }
        XCTAssertNotNil(model.profile?.onboardingCompletedAt)

        let relaunched = makeTestAppModel(
            authService: auth,
            store: makeTestPhase1Store(namespace: namespace),
            subscriptionService: MockSubscriptionService(initialStatus: .active)
        )
        relaunched.activate()
        try await waitUntil { relaunched.profileID != nil && relaunched.launchDestination != .loading }
        XCTAssertEqual(relaunched.launchDestination, .home)
        XCTAssertEqual(relaunched.profile?.displayName, "QA Entitled")
        XCTAssertNotNil(relaunched.profile?.onboardingCompletedAt)
    }

    func testDisplayNameUpdateDoesNotManufactureCompletionAndRejectsWrongAccountOrWriteFault() async throws {
        let dbPath = temporaryDatabasePath()
        let database = try LocalDatabase(path: dbPath)
        let userID = UUID()
        let otherUserID = UUID()
        let now = Phase1CFixture.now
        let incomplete = try await database.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: now.addingTimeInterval(3600),
            now: now
        )
        XCTAssertNil(incomplete.onboardingCompletedAt)

        let updated = try await database.updateProfileDisplayName(
            "Incomplete User",
            profileID: incomplete.id,
            userID: userID
        )
        XCTAssertEqual(updated.displayName, "Incomplete User")
        XCTAssertNil(updated.onboardingCompletedAt, "Display name update must never manufacture onboarding completion")

        await XCTAssertThrowsErrorAsync {
            _ = try await database.updateProfileDisplayName(
                "Hijack",
                profileID: incomplete.id,
                userID: otherUserID
            )
        }
        let afterWrongAccount = try await database.profile(id: incomplete.id)
        XCTAssertEqual(afterWrongAccount?.displayName, "Incomplete User")

        let failingDB = try LocalDatabase(path: dbPath, writeFault: FailingLocalWrite())
        await XCTAssertThrowsErrorAsync {
            _ = try await failingDB.updateProfileDisplayName(
                "Failed Write",
                profileID: incomplete.id,
                userID: userID
            )
        }
        let afterFault = try await database.profile(id: incomplete.id)
        XCTAssertEqual(afterFault?.displayName, "Incomplete User")
    }

    @MainActor
    private func startOnboarding(_ model: AppModel) async throws {
        model.activate()
        try await waitUntil { model.launchDestination != .loading }
        XCTAssertEqual(model.launchDestination, .splash)
        XCTAssertNil(model.profileID)
        model.continueFromSplash()
        for page in FeatureIntroductionPage.allCases.indices {
            XCTAssertEqual(model.launchDestination, .introduction(page))
            model.advanceIntroduction(from: page)
        }
        XCTAssertEqual(model.launchDestination, .authentication)
        model.signIn(provider: .apple)
        try await waitUntil { model.launchDestination == .question(.episodeFrequency) }
    }

    @MainActor
    private func waitUntil(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let start = DispatchTime.now().uptimeNanoseconds
        while !condition() {
            if DispatchTime.now().uptimeNanoseconds - start > timeoutNanoseconds {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

private final class OnboardingWakeScheduler: WakeAlarmScheduling, @unchecked Sendable {
    func authorizationState() -> AlarmManager.AuthorizationState {
        .authorized
    }

    func requestAuthorization() async throws -> AlarmManager.AuthorizationState {
        .authorized
    }

    func alarmIDs() throws -> [UUID] {
        []
    }

    func schedule(
        id: UUID,
        configuration _: AlarmManager.AlarmConfiguration<WakeAlarmMetadata>
    ) async throws -> UUID {
        id
    }

    func cancel(id _: UUID) throws {}
}
