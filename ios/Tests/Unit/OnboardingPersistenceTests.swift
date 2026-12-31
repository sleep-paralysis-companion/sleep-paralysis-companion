import AlarmKit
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
