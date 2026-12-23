import Foundation
import PostHog
@testable import SleepParalysisCompanion
import Synchronization
import XCTest

final class SpyUsageAnalyticsRecorder: UsageAnalyticsRecording, Sendable {
    struct TrackedEvent: Equatable, Sendable {
        let event: UsageAnalyticsEvent
        let parameters: [String: String]
    }

    private struct State: Sendable {
        var identifiedUserIDs: [UUID?] = []
        var events: [TrackedEvent] = []
    }

    private let state = Mutex<State>(State())

    var identifiedUserIDs: [UUID?] {
        state.withLock { $0.identifiedUserIDs }
    }

    var events: [TrackedEvent] {
        state.withLock { $0.events }
    }

    func identify(userID: UUID?) {
        state.withLock {
            $0.identifiedUserIDs.append(userID)
        }
    }

    func track(_ event: UsageAnalyticsEvent, parameters: [String: String]) {
        state.withLock {
            $0.events.append(TrackedEvent(event: event, parameters: parameters))
        }
    }

    func clear() {
        state.withLock {
            $0.events.removeAll()
            $0.identifiedUserIDs.removeAll()
        }
    }
}

final class UsageAnalyticsTests: XCTestCase {
    @MainActor
    func testColdAndForegroundAppOpenEvents() async {
        let spy = SpyUsageAnalyticsRecorder()
        let session = Phase1BFixture.session()
        let store = makeTestPhase1Store(namespace: "test-analytics-open-\(UUID().uuidString)")
        _ = try? await store.resume(session: session)

        let authService = ScriptedOAuthSessionService(restoreResult: .fresh(session))
        let model = makeTestAppModel(
            authService: authService,
            store: store,
            analytics: spy
        )

        // Initial .active scene phase before activate completes must not fire foreground open
        model.handleScenePhase(.active)
        XCTAssertTrue(spy.events.isEmpty, "Initial .active scenePhase must not double-count app_opened")

        model.activate()
        await waitForAppModel {
            model.launchDestination != .loading
        }

        let coldOpenEvents = spy.events.filter { $0.event == .appOpened }
        XCTAssertEqual(coldOpenEvents.count, 1)
        XCTAssertEqual(coldOpenEvents.first?.parameters["open_type"], "cold")

        // Redundant .active scenePhase right after cold launch without backgrounding must not fire
        model.handleScenePhase(.active)
        let openEventsAfterActive = spy.events.filter { $0.event == .appOpened }
        XCTAssertEqual(openEventsAfterActive.count, 1, "Redundant active phase must not double fire")

        // Background then active -> fires foreground open
        model.handleScenePhase(.background)
        model.handleScenePhase(.active)

        let allOpenEvents = spy.events.filter { $0.event == .appOpened }
        XCTAssertEqual(allOpenEvents.count, 2)
        XCTAssertEqual(allOpenEvents[0].parameters["open_type"], "cold")
        XCTAssertEqual(allOpenEvents[1].parameters["open_type"], "foreground")

        // Inactive then active -> must NOT fire foreground open
        model.handleScenePhase(.inactive)
        model.handleScenePhase(.active)

        let finalOpenEvents = spy.events.filter { $0.event == .appOpened }
        XCTAssertEqual(finalOpenEvents.count, 2, "Transient .inactive -> .active must not fire foreground open")
    }

    @MainActor
    func testPlayPersonalClipFiresRecordingPlayedWithNoPIIOrClipID() async throws {
        let spy = SpyUsageAnalyticsRecorder()
        let profileID = UUID()
        let userID = UUID()
        let clipID = UUID()

        let store = makeTestPhase1Store(namespace: "test-analytics-personal-\(UUID().uuidString)")
        let audioFiles = PersonalAudioFileStore()
        let model = AppModel(
            environment: .development,
            accessPolicy: AccessPolicy(),
            store: store,
            authentication: UnavailableOAuthSessionService(),
            audioFiles: audioFiles,
            logger: NoOpPrivacySafeLogger(),
            analytics: spy
        )
        model.setSessionForTesting(profileID: profileID, userID: userID)

        guard let bundled = SystemAudioAssets.bundledURL(for: "SPCWakeUpGentleLoop.caf") else {
            XCTFail("Bundled CAF must exist for audio import test")
            return
        }

        let recordingURL = try await audioFiles.recordingURL(profileID: profileID, clipID: clipID)
        let cafURL = recordingURL.deletingPathExtension().appendingPathExtension("caf")
        try FileManager.default.copyItem(at: bundled, to: cafURL)

        let clip = PersonalAudioClipMetadata(
            id: clipID,
            profileID: profileID,
            source: .imported,
            storageFormat: .caf,
            byteCount: 1024,
            durationMilliseconds: 5000,
            createdOrImportedAt: Date(),
            availability: .ready,
            protectionVersion: 1
        )
        model.setPersonalClipsForTesting([clip])

        model.play(clip)

        // Wait for playback to begin
        try await Task.sleep(nanoseconds: 300_000_000)

        let playedEvents = spy.events.filter { $0.event == .recordingPlayed }
        XCTAssertFalse(playedEvents.isEmpty, "play(clip) must fire recording_played")

        for event in playedEvents {
            XCTAssertEqual(event.parameters["source"], "personal")
            XCTAssertNil(event.parameters["clip_id"], "clip.id must not be tracked")
            XCTAssertNil(event.parameters["asset_id"])
            XCTAssertNil(event.parameters["filename"])
            XCTAssertNil(event.parameters["duration"])
            // Verify no parameter value contains the clip ID
            for (key, value) in event.parameters {
                XCTAssertFalse(
                    value.contains(clipID.uuidString),
                    "Parameter \(key) contains clip UUID which violates privacy contract"
                )
            }
        }
    }

    @MainActor
    func testPlayCatalogAssetFiresRecordingPlayedWithAssetIDAndCategory() {
        let spy = SpyUsageAnalyticsRecorder()
        let model = makeTestAppModel(analytics: spy)

        guard let asset = CatalogAudioManifest.bundled.assets.first(where: { $0.id == "quick-unwind" }) else {
            XCTFail("quick-unwind bundled asset must exist")
            return
        }

        model.playCatalogAsset(asset)

        let playedEvents = spy.events.filter { $0.event == .recordingPlayed }
        XCTAssertEqual(playedEvents.count, 1)
        XCTAssertEqual(playedEvents.first?.parameters["source"], "catalog")
        XCTAssertEqual(playedEvents.first?.parameters["asset_id"], "quick-unwind")
        XCTAssertEqual(playedEvents.first?.parameters["category"], asset.category.rawValue)
    }

    @MainActor
    func testSubmitCheckInFiresDailyCheckInSubmittedWithOnlyOccurrenceAndIsEdit() async {
        let spy = SpyUsageAnalyticsRecorder()
        let session = Phase1BFixture.session()
        let store = makeTestPhase1Store(namespace: "test-analytics-checkin-\(UUID().uuidString)")
        guard let snapshot = try? await store.resume(session: session) else {
            XCTFail("store.resume must succeed")
            return
        }

        let model = makeTestAppModel(store: store, analytics: spy)
        model.setSessionForTesting(profileID: snapshot.profile.id, userID: session.userID)

        let form = MorningCheckInForm(
            occurrence: .yes,
            presentState: .fineNow,
            spcOutcome: .calmer,
            postEpisodeSupport: .partnerCall,
            sleepHelpOutcome: nil
        )

        let success = await model.submitCheckIn(form)
        XCTAssertTrue(success)

        let checkInEvents = spy.events.filter { $0.event == .dailyCheckInSubmitted }
        XCTAssertEqual(checkInEvents.count, 1)

        let params = checkInEvents[0].parameters
        XCTAssertEqual(params["occurrence"], "yes")
        XCTAssertEqual(params["is_edit"], "false")

        // Strictly verify sensitive data is omitted
        XCTAssertNil(params["presentState"])
        XCTAssertNil(params["present_state"])
        XCTAssertNil(params["spcOutcome"])
        XCTAssertNil(params["spc_outcome"])
        XCTAssertNil(params["postEpisodeSupport"])
        XCTAssertNil(params["post_episode_support"])
        XCTAssertNil(params["sleepHelpOutcome"])
        XCTAssertNil(params["sleep_help_outcome"])
        XCTAssertNil(params["note"])

        // Test editing an existing check-in
        guard let savedCheckIn = model.checkIns.first else {
            XCTFail("Saved check-in must exist")
            return
        }

        let editSuccess = await model.submitCheckIn(form, editing: savedCheckIn)
        XCTAssertTrue(editSuccess)

        let allCheckInEvents = spy.events.filter { $0.event == .dailyCheckInSubmitted }
        XCTAssertEqual(allCheckInEvents.count, 2)
        XCTAssertEqual(allCheckInEvents[1].parameters["occurrence"], "yes")
        XCTAssertEqual(allCheckInEvents[1].parameters["is_edit"], "true")
    }

    @MainActor
    func testSleepSessionLifecycleEvents() {
        let spy = SpyUsageAnalyticsRecorder()
        let model = makeTestAppModel(analytics: spy)
        model.setSessionForTesting(profileID: UUID(), userID: UUID())
        model.setLaunchDestinationForTesting(.home)

        // Start session
        model.startSleepSession()
        let startEvents = spy.events.filter { $0.event == .sleepSessionStarted }
        XCTAssertEqual(startEvents.count, 1)
        XCTAssertEqual(startEvents.first?.parameters["entry"], "sleep_session")

        // Re-entering active sleep session must not fire started event again
        model.startSleepSession()
        let reenterEvents = spy.events.filter { $0.event == .sleepSessionStarted }
        XCTAssertEqual(reenterEvents.count, 1, "Re-entering sleep session must not double count")

        // End session
        model.endSleepSession()
        let endEvents = spy.events.filter { $0.event == .sleepSessionEnded }
        XCTAssertEqual(endEvents.count, 1)
        XCTAssertNotNil(endEvents.first?.parameters["duration_minutes"])

        // Start unwind session
        model.startUnwindSession()
        let unwindStartEvents = spy.events.filter { $0.event == .sleepSessionStarted }
        XCTAssertEqual(unwindStartEvents.count, 2)
        XCTAssertEqual(unwindStartEvents[1].parameters["entry"], "unwind_player")

        model.endSleepSession()
        let allEndEvents = spy.events.filter { $0.event == .sleepSessionEnded }
        XCTAssertEqual(allEndEvents.count, 2)
    }

    @MainActor
    func testAlarmLifecycleEvents() {
        let spy = SpyUsageAnalyticsRecorder()
        let model = makeTestAppModel(analytics: spy)
        model.setSessionForTesting(profileID: UUID(), userID: UUID())
        model.setLaunchDestinationForTesting(.home)

        // Toggle schedule
        model.toggleTonightSchedule(enabled: true)
        let toggleEvents = spy.events.filter { $0.event == .alarmToggled }
        XCTAssertFalse(toggleEvents.isEmpty)
        XCTAssertEqual(toggleEvents.first?.parameters["enabled"], "true")

        // Trigger alarm
        model.triggerAlarmRinging(schedule: nil, isSnooze: false)
        let triggerEvents = spy.events.filter { $0.event == .alarmTriggered }
        XCTAssertEqual(triggerEvents.count, 1)
        XCTAssertEqual(triggerEvents.first?.parameters["is_snooze"], "false")

        // Snooze alarm
        model.snoozeAlarm(minutes: 5)
        let snoozeEvents = spy.events.filter { $0.event == .alarmSnoozed }
        XCTAssertEqual(snoozeEvents.count, 1)

        // Trigger snooze ringing
        model.triggerAlarmRinging(schedule: nil, isSnooze: true)
        let snoozeTriggerEvents = spy.events.filter { $0.event == .alarmTriggered }
        XCTAssertEqual(snoozeTriggerEvents.count, 2)
        XCTAssertEqual(snoozeTriggerEvents[1].parameters["is_snooze"], "true")

        // Stop alarm
        model.stopAlarm()
        let stopEvents = spy.events.filter { $0.event == .alarmStopped }
        XCTAssertEqual(stopEvents.count, 1)
    }

    @MainActor
    func testIdentifyUserOnResumeAndClear() async {
        let spy = SpyUsageAnalyticsRecorder()
        let session = Phase1BFixture.session()
        let store = makeTestPhase1Store(namespace: "test-analytics-identify-\(UUID().uuidString)")
        _ = try? await store.resume(session: session)

        let authService = ScriptedOAuthSessionService(restoreResult: .fresh(session))
        let model = makeTestAppModel(
            authService: authService,
            store: store,
            analytics: spy
        )

        model.activate()
        await waitForAppModel {
            model.launchDestination != .loading
        }

        XCTAssertTrue(spy.identifiedUserIDs.contains(session.userID))

        // Sign out / clear state clears identification
        model.signOut()
        await waitForAppModel {
            model.accountAccessState == .signedOut
        }
        XCTAssertTrue(spy.identifiedUserIDs.contains(where: { $0 == nil }))
    }

    @MainActor
    func testPostHogUsageAnalyticsRecorderConfigurationGating() {
        defer {
            PostHogSDK.shared.reset()
            PostHogSDK.shared.close()
        }

        let invalidKeys: [String?] = [
            nil,
            "",
            "   ",
            "$(SPC_POSTHOG_API_KEY)",
            "phc_replace_with_project_token",
        ]

        for rawAPIKey in invalidKeys {
            let recorder = AppCompositionRoot.makeUsageAnalyticsRecorder(
                rawAPIKey: rawAPIKey,
                rawHost: "https://us.i.posthog.com",
                isTestingOrDisabled: false
            )
            XCTAssertTrue(
                recorder is NoOpUsageAnalyticsRecorder,
                "Expected NoOpUsageAnalyticsRecorder for rawAPIKey: \(String(describing: rawAPIKey))"
            )
        }

        let invalidHosts = [
            "http://insecure.example",
            "not a url",
            "https://",
        ]

        for rawHost in invalidHosts {
            let recorder = AppCompositionRoot.makeUsageAnalyticsRecorder(
                rawAPIKey: "phc_test_project_token_123",
                rawHost: rawHost,
                isTestingOrDisabled: false
            )
            XCTAssertTrue(
                recorder is NoOpUsageAnalyticsRecorder,
                "Expected NoOpUsageAnalyticsRecorder for invalid rawHost: \(rawHost)"
            )
        }

        let disabledRecorder = AppCompositionRoot.makeUsageAnalyticsRecorder(
            rawAPIKey: "phc_test_project_token_123",
            rawHost: "https://us.i.posthog.com",
            isTestingOrDisabled: true
        )
        XCTAssertTrue(disabledRecorder is NoOpUsageAnalyticsRecorder)

        for rawHost in [nil, "", "$(SPC_POSTHOG_HOST)", "https://us.i.posthog.com"] as [String?] {
            let enabledRecorder = AppCompositionRoot.makeUsageAnalyticsRecorder(
                rawAPIKey: "  phc_test_project_token_123  ",
                rawHost: rawHost,
                isTestingOrDisabled: false
            )
            guard let postHogRecorder = enabledRecorder as? PostHogUsageAnalyticsRecorder else {
                XCTFail("Expected PostHogUsageAnalyticsRecorder for rawHost: \(String(describing: rawHost))")
                continue
            }
            XCTAssertEqual(postHogRecorder.apiKey, "phc_test_project_token_123")
            XCTAssertEqual(postHogRecorder.host, "https://us.i.posthog.com")
            PostHogSDK.shared.close()
        }
    }

    @MainActor
    func testSubscriptionFunnelAnalyticsEventsTrackPrivacySafeParameters() async {
        let spy = SpyUsageAnalyticsRecorder()
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService, analytics: spy)
        model.setSessionForTesting(profileID: UUID(), userID: UUID())
        model.setLaunchDestinationForTesting(.home)

        // 1. Gated route triggers paywall_viewed with gate source
        model.open(.curatedAudioLibrary)
        XCTAssertTrue(
            spy.events.contains(
                SpyUsageAnalyticsRecorder.TrackedEvent(
                    event: .paywallViewed,
                    parameters: ["source": "gate_curated_audio"]
                )
            )
        )

        // 2. Failed purchase tracks purchase_started and purchase_failed without PII/tokens
        await mockService.setSimulatedPurchaseError(SubscriptionError.networkError("Connection lost"))
        await model.purchase(tier: .annual)
        XCTAssertTrue(
            spy.events.contains(
                SpyUsageAnalyticsRecorder.TrackedEvent(
                    event: .purchaseStarted,
                    parameters: ["tier": SubscriptionProductTier.annual.rawValue]
                )
            )
        )
        XCTAssertTrue(
            spy.events.contains(
                SpyUsageAnalyticsRecorder.TrackedEvent(
                    event: .purchaseFailed,
                    parameters: [
                        "tier": SubscriptionProductTier.annual.rawValue,
                        "reason": "network_error",
                    ]
                )
            )
        )

        // 3. Successful purchase tracks purchase_succeeded
        await mockService.setSimulatedPurchaseError(nil)
        await mockService.setSimulatedOutcome(.mockSuccess(.monthly))
        await model.purchase(tier: .monthly)
        XCTAssertTrue(
            spy.events.contains(
                SpyUsageAnalyticsRecorder.TrackedEvent(
                    event: .purchaseSucceeded,
                    parameters: ["tier": SubscriptionProductTier.monthly.rawValue]
                )
            )
        )

        // 4. Restore tracks restore_tapped with source
        model.dismissPaywall()
        await model.restorePurchases()
        XCTAssertTrue(
            spy.events.contains(
                SpyUsageAnalyticsRecorder.TrackedEvent(
                    event: .restoreTapped,
                    parameters: ["source": "settings"]
                )
            )
        )
    }

    @MainActor
    func testOnboardingPlanPurchaseAndRestoreAnalyticsIncludeOnboardingSource() async {
        let purchaseSpy = SpyUsageAnalyticsRecorder()
        let purchaseService = MockSubscriptionService(initialStatus: .inactive)
        let purchaseModel = makeTestAppModel(
            subscriptionService: purchaseService,
            analytics: purchaseSpy
        )
        purchaseModel.setLaunchDestinationForTesting(.chooseYourPlan)

        await purchaseModel.purchase(tier: .annual)

        XCTAssertTrue(
            purchaseSpy.events.contains(
                SpyUsageAnalyticsRecorder.TrackedEvent(
                    event: .purchaseStarted,
                    parameters: ["tier": SubscriptionProductTier.annual.rawValue, "source": "onboarding"]
                )
            )
        )
        XCTAssertTrue(
            purchaseSpy.events.contains(
                SpyUsageAnalyticsRecorder.TrackedEvent(
                    event: .purchaseSucceeded,
                    parameters: ["tier": SubscriptionProductTier.annual.rawValue, "source": "onboarding"]
                )
            )
        )

        let restoreSpy = SpyUsageAnalyticsRecorder()
        let activeStatus = SubscriptionEntitlementStatus.active(
            tier: .monthly,
            expirationDate: Date().addingTimeInterval(86400 * 30),
            isInTrial: false,
            isAutoRenewOn: true
        )
        let restoreModel = makeTestAppModel(
            subscriptionService: MockSubscriptionService(initialStatus: activeStatus),
            analytics: restoreSpy
        )
        restoreModel.setLaunchDestinationForTesting(.chooseYourPlan)

        await restoreModel.restorePurchases()

        XCTAssertTrue(
            restoreSpy.events.contains(
                SpyUsageAnalyticsRecorder.TrackedEvent(
                    event: .restoreTapped,
                    parameters: ["source": "onboarding"]
                )
            )
        )
        XCTAssertEqual(restoreModel.launchDestination, .home)
    }
}
