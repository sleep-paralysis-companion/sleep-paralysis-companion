import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class NavigationStateTests: XCTestCase {
    func testEverySupportedDeepLinkResolvesToAnExplicitLocalRoute() throws {
        let resolver = DeepLinkResolver()
        let routes: [(String, AppRoute)] = [
            ("spc://audio", .audioLibrary),
            ("spc://player", .audioPlayer),
            ("spc://audio-player", .audioPlayer),
            ("spc://catalog", .curatedAudioLibrary),
            ("spc://schedule", .alarmHistory),
            ("spc://checkin", .morningCheckIn),
            ("spc://history", .checkInHistory),
            ("spc://checkin-history", .checkInHistory),
            ("spc://privacy", .dataPrivacy),
            ("spc://help", .helpLegal),
            ("spc://account", .account),
        ]

        for (value, expected) in routes {
            XCTAssertEqual(try resolver.route(for: XCTUnwrap(URL(string: value))), expected)
        }
    }

    func testUnknownOrNonAppDeepLinksAreRejected() throws {
        let resolver = DeepLinkResolver()
        XCTAssertNil(try resolver.route(for: XCTUnwrap(URL(string: "spc://unknown"))))
        XCTAssertNil(try resolver.route(for: XCTUnwrap(URL(string: "https://example.invalid"))))
    }

    func testRestorationRoundTripRequiresMatchingProfileAndCurrentVersion() throws {
        let profileID = UUID()
        let envelope = RouteRestorationEnvelope(
            profileID: profileID,
            selectedTab: .me,
            path: [.dataPrivacy, .helpLegal],
            sheet: .structuredExport
        )
        let codec = RouteRestorationCodec()
        let encoded = try XCTUnwrap(codec.encode(envelope))

        XCTAssertEqual(codec.decode(encoded, profileID: profileID), envelope)
        XCTAssertNil(codec.decode(encoded, profileID: UUID()))
        XCTAssertNil(codec.decode("not-base64", profileID: profileID))
    }

    func testSleepScheduleRejectsInvalidClockAndReminderValues() {
        XCTAssertTrue(SleepSchedule.defaultValue.isValid)

        var invalidHour = SleepSchedule.defaultValue
        invalidHour.sleepHour = 24
        XCTAssertFalse(invalidHour.isValid)

        var invalidMinute = SleepSchedule.defaultValue
        invalidMinute.wakeMinute = 60
        XCTAssertFalse(invalidMinute.isValid)

        var invalidReminder = SleepSchedule.defaultValue
        invalidReminder.reminderLeadMinutes = 7
        XCTAssertFalse(invalidReminder.isValid)
    }

    func testMorningCheckInCanSubmitAfterTheEpisodeAnswerWhenLaterQuestionsAreSkipped() {
        XCTAssertFalse(MorningCheckInForm().canSubmit)
        XCTAssertTrue(MorningCheckInForm(occurrence: .no).canSubmit)
        XCTAssertTrue(MorningCheckInForm(occurrence: .no, sleepHelpOutcome: .audioHelped).canSubmit)
        XCTAssertTrue(MorningCheckInForm(occurrence: .yes).canSubmit)
        XCTAssertTrue(
            MorningCheckInForm(
                occurrence: .yes,
                presentState: .fineNow,
                spcOutcome: .calmer,
                postEpisodeSupport: .calmingAudio
            ).canSubmit
        )
    }

    func testHomeTabDecodesFromJSON() throws {
        let json = Data("\"home\"".utf8)
        let tab = try JSONDecoder().decode(AppTab.self, from: json)
        XCTAssertEqual(tab, .home)
    }

    @MainActor
    func testGroundingAndEpisodeDeepLinksStartSleepSessionAndRecoveryAudio() throws {
        for rawURL in ["spc://grounding", "spc://episode"] {
            let model = makeTestAppModel()
            model.setLaunchDestinationForTesting(.home)
            XCTAssertNil(model.sleepSessionStartedAt)
            XCTAssertFalse(model.isSleepSessionPresented)

            try model.openDeepLink(XCTUnwrap(URL(string: rawURL)))

            XCTAssertNotNil(model.sleepSessionStartedAt)
            XCTAssertTrue(model.isSleepSessionPresented)
            XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")
            XCTAssertEqual(model.sleepSessionAudioStatus, .playing)
            model.endSleepSession()
        }
    }

    @MainActor
    func testOAuthCallbackDeepLinkProducesNoNavigationOrFeedback() async throws {
        let resolver = DeepLinkResolver()
        let callbackURL = try XCTUnwrap(URL(string: "spc://auth/callback?code=abc&state=xyz"))

        // Resolver must reject unrouted OAuth callback URL
        XCTAssertNil(resolver.route(for: callbackURL))

        // 1. Signed-out state: openDeepLink produces no navigation change, no feedback banner
        let signedOutModel = makeTestAppModel()
        signedOutModel.activate()
        await waitForAppModel {
            signedOutModel.launchDestination == .splash
        }
        signedOutModel.continueFromSplash()
        signedOutModel.skipIntroduction()
        XCTAssertEqual(signedOutModel.launchDestination, .authentication)
        XCTAssertEqual(signedOutModel.selectedTab, .sleep)
        XCTAssertEqual(signedOutModel.path, [])
        XCTAssertNil(signedOutModel.feedbackMessage)

        signedOutModel.openDeepLink(callbackURL)

        XCTAssertEqual(signedOutModel.launchDestination, .authentication)
        XCTAssertEqual(signedOutModel.selectedTab, .sleep)
        XCTAssertEqual(signedOutModel.path, [])
        XCTAssertNil(signedOutModel.feedbackMessage)

        // 2. Signed-in state: openDeepLink produces no navigation change, no feedback banner
        let signedInModel = makeTestAppModel()
        signedInModel.setLaunchDestinationForTesting(.home)
        XCTAssertEqual(signedInModel.launchDestination, .home)

        signedInModel.selectTab(.me)
        signedInModel.open(.helpLegal)
        XCTAssertEqual(signedInModel.selectedTab, .me)
        XCTAssertEqual(signedInModel.path, [.helpLegal])
        XCTAssertNil(signedInModel.feedbackMessage)

        signedInModel.openDeepLink(callbackURL)

        XCTAssertEqual(signedInModel.launchDestination, .home)
        XCTAssertEqual(signedInModel.selectedTab, .me)
        XCTAssertEqual(signedInModel.path, [.helpLegal])
        XCTAssertNil(signedInModel.feedbackMessage)
    }

    @MainActor
    func testMeTabAccountNavigationAndSignOutFlow() async {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        let profileID = UUID()
        let userID = UUID()
        model.setSessionForTesting(profileID: profileID, userID: userID)

        model.selectTab(.me)
        XCTAssertEqual(model.selectedTab, .me)
        XCTAssertEqual(model.path, [])

        // User taps Account row
        model.open(.account)
        XCTAssertEqual(model.path, [.account])

        // User pops back to Me
        model.setPath(Array(model.path.dropLast()))
        XCTAssertEqual(model.path, [])

        // User taps Log Out and confirms in dialog
        model.signOut()

        await waitForAppModel {
            model.launchDestination == .authentication
        }

        XCTAssertEqual(model.launchDestination, .authentication)
        XCTAssertNil(model.profileID)
        XCTAssertNil(model.userID)
    }
}

@MainActor
extension NavigationStateTests {
    private func returningModel(premium: Bool = false) async throws -> AppModel {
        let store = makeTestPhase1Store()
        let session = AuthenticationSessionMaterial(
            userID: UUID(),
            provider: .apple,
            accessToken: "synthetic",
            refreshToken: "synthetic",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let profile = try await store.resume(session: session).profile
        try await store.saveDraft(QuestionnaireDraft(
            id: UUID(),
            profileID: profile.id,
            accountUserID: session.userID,
            episodeFrequency: .weekly,
            postEpisodeFeeling: .awakeScared,
            calmingPersonContext: .alone,
            createdAt: Date(),
            updatedAt: Date()
        ))
        _ = try await store.completeQuestionnaire(profileID: profile.id, userID: session.userID)
        var schedule = SleepSchedule.defaultValue
        schedule.isEnabled = false
        _ = try await store.saveSchedule(schedule, profileID: profile.id, userID: session.userID)
        return makeTestAppModel(
            authService: ScriptedOAuthSessionService(restoreResult: .fresh(session)),
            store: store,
            subscriptionService: MockSubscriptionService(initialStatus: premium ? .active : .inactive)
        )
    }

    func testWarmScheduleAndActiveSessionPresentation() async throws {
        let model = try await returningModel()
        model.activate()
        await waitForAppModel { model.launchDestination == .home }
        try model.openDeepLink(XCTUnwrap(URL(string: "spc://schedule")))
        XCTAssertEqual(model.path, [.alarmHistory])
        model.setPath([])
        model.startSleepSession()
        defer { model.endSleepSession() }
        try model.openDeepLink(XCTUnwrap(URL(string: "spc://help")))
        XCTAssertTrue(model.isSleepSessionPresented)
        XCTAssertEqual(model.path, [.helpLegal])
        model.minimizeSleepSession()
        XCTAssertEqual(model.path, [.helpLegal])
    }

    func testColdNavigationOnceAfterRestoration() async throws {
        for (host, expected) in [
            ("schedule", AppRoute.alarmHistory),
            ("privacy", .dataPrivacy),
            ("account", .account),
            ("help", .helpLegal),
        ] {
            let model = try await returningModel()
            model.activate()
            XCTAssertEqual(model.launchDestination, .loading)
            try model.openDeepLink(XCTUnwrap(URL(string: "spc://" + host)))
            XCTAssertEqual(model.path, [])
            await waitForAppModel { model.launchDestination == .home }
            XCTAssertEqual(model.path, [expected])
            model.setPath([])
            model.activate()
            await waitForAppModel { model.launchDestination == .home }
            XCTAssertEqual(model.path, [])
        }
    }

    func testColdCheckInUsesAccessPolicyEvenBeforeActivation() async throws {
        for premium in [false, true] {
            let model = try await returningModel(premium: premium)
            try model.openDeepLink(XCTUnwrap(URL(string: "spc://checkin")))
            model.activate()
            await waitForAppModel { model.launchDestination == .home }
            XCTAssertEqual(model.isPaywallPresented, !premium)
            XCTAssertEqual(model.isMorningCheckInPresented, premium)
            XCTAssertEqual(model.path, premium ? [.morningCheckIn] : [])
        }
    }

    func testReplacedActivationDropsRouteAndIgnoresUnrelatedURLs() async throws {
        let model = try await returningModel()
        model.activate()
        try model.openDeepLink(XCTUnwrap(URL(string: "spc://privacy")))
        model.activate()
        for value in ["spc://auth/callback?code=synthetic", "spc://unknown", "https://example.invalid"] {
            try model.openDeepLink(XCTUnwrap(URL(string: value)))
        }
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertEqual(model.path, [])
        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertNil(model.feedbackMessage)
    }

    func testColdRouteBoundToPreviousIdentityCannotReachDifferentProfile() async throws {
        let model = try await returningModel()
        let previous = UUID()
        model.setSessionForTesting(profileID: previous, userID: UUID())
        model.activate()
        try model.openDeepLink(XCTUnwrap(URL(string: "spc://account")))
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertNotEqual(model.profileID, previous)
        XCTAssertEqual(model.path, [])
    }
}
