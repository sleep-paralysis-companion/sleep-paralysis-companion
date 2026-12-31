import Foundation
@testable import SleepParalysisCompanion
import XCTest

@MainActor
final class AppModelAccessPolicyTests: XCTestCase {
    // MARK: - Entitlement Initialization and Reactive Streaming

    func testAppModelInitializesWithInactiveEntitlementAndUpdatesReactively() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        await mockService.setSimulatedSubscriptionGroupID("21443422")
        let model = makeTestAppModel(subscriptionService: mockService)

        XCTAssertFalse(model.subscriptionEntitlement.isActive)
        XCTAssertEqual(model.subscriptionEntitlement.premiumAccess, .unavailable)

        model.activate()

        // Wait for activate to complete product loading and refresh
        await waitForAppModel {
            !model.availableProducts.isEmpty && model.subscriptionGroupID == "21443422"
        }

        // Publish active entitlement update from service
        let activeStatus = SubscriptionEntitlementStatus.active(
            tier: .annual,
            expirationDate: Date().addingTimeInterval(86400 * 365),
            isInTrial: false,
            isAutoRenewOn: true
        )
        await mockService.setEntitlement(activeStatus)

        // Verify AppModel reactively updates its published state
        await waitForAppModel {
            model.subscriptionEntitlement.isActive && model.subscriptionEntitlement.activeTier == .annual
        }

        XCTAssertTrue(model.subscriptionEntitlement.isActive)
        XCTAssertEqual(model.subscriptionEntitlement.premiumAccess, .active)
        XCTAssertEqual(model.subscriptionEntitlement.activeTier, .annual)
    }

    // MARK: - Capability Access Checking (Gating)

    func testCheckAccessReturnsFalseWhenInactiveAndTrueWhenActive() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        // When inactive: all premium capabilities must be gated (return false)
        XCTAssertFalse(model.checkAccess(for: .curatedAudio))
        XCTAssertFalse(model.checkAccess(for: .personalAudio))
        XCTAssertFalse(model.checkAccess(for: .checkInHistory))

        // Activate entitlement
        await mockService.setEntitlement(.active)
        model.activate()

        await waitForAppModel {
            model.subscriptionEntitlement.isActive
        }

        // When active: all premium capabilities must be granted (return true)
        XCTAssertTrue(model.checkAccess(for: .curatedAudio))
        XCTAssertTrue(model.checkAccess(for: .personalAudio))
        XCTAssertTrue(model.checkAccess(for: .checkInHistory))
    }

    func testRevokedEntitlementIsNeverGrantedPremiumAccess() async {
        let mockService = MockSubscriptionService(initialStatus: .revoked)
        let model = makeTestAppModel(subscriptionService: mockService)

        model.activate()
        await waitForAppModel {
            model.subscriptionEntitlement.isRevoked
        }

        XCTAssertEqual(model.subscriptionEntitlement.premiumAccess, .unavailable)
        XCTAssertFalse(model.checkAccess(for: .curatedAudio))
        XCTAssertFalse(model.checkAccess(for: .personalAudio))
        XCTAssertFalse(model.checkAccess(for: .checkInHistory))
        XCTAssertTrue(model.checkAccess(for: .alarm))
        XCTAssertTrue(model.checkAccess(for: .emergencyGrounding))
    }

    // MARK: - Gated Execution

    func testExecuteGatedOpensPaywallWhenInactiveAndExecutesClosureWhenActive() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        var closureExecuted = false
        XCTAssertFalse(model.isPaywallPresented)

        // When unentitled: closure must not execute; paywall must be presented
        model.executeGated(capability: .checkInHistory) {
            closureExecuted = true
        }

        XCTAssertFalse(closureExecuted)
        XCTAssertTrue(model.isPaywallPresented)

        // Dismiss paywall
        model.dismissPaywall()
        XCTAssertFalse(model.isPaywallPresented)

        // Test with .personalAudio when unentitled
        model.executeGated(capability: .personalAudio) {
            closureExecuted = true
        }
        XCTAssertFalse(closureExecuted)
        XCTAssertTrue(model.isPaywallPresented)

        // Dismiss paywall
        model.dismissPaywall()
        XCTAssertFalse(model.isPaywallPresented)

        // Test with .curatedAudio when unentitled
        model.executeGated(capability: .curatedAudio) {
            closureExecuted = true
        }
        XCTAssertFalse(closureExecuted)
        XCTAssertTrue(model.isPaywallPresented)

        // Now activate premium
        await mockService.setEntitlement(.active)
        model.activate()

        await waitForAppModel {
            model.subscriptionEntitlement.isActive
        }

        // When entitled: closure must execute and paywall remains dismissed
        model.dismissPaywall()
        closureExecuted = false

        model.executeGated(capability: .checkInHistory) {
            closureExecuted = true
        }

        XCTAssertTrue(closureExecuted)
        XCTAssertFalse(model.isPaywallPresented)

        closureExecuted = false
        model.executeGated(capability: .curatedAudio) {
            closureExecuted = true
        }
        XCTAssertTrue(closureExecuted)
        XCTAssertFalse(model.isPaywallPresented)
    }

    func testExecuteGatedDoesNotOpenPaywallWhenCapabilityIsUnavailable() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        var closureExecuted = false
        model.executeGated(
            capability: .curatedAudio,
            release: ReleaseGates(enabled: [])
        ) {
            closureExecuted = true
        }

        XCTAssertFalse(closureExecuted)
        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertEqual(model.feedbackMessage, "This feature is currently unavailable.")

        await mockService.setEntitlement(.active)
        model.activate()
        await waitForAppModel { model.subscriptionEntitlement.isActive }

        model.feedbackMessage = nil
        model.executeGated(
            capability: .personalAudio,
            external: ExternalAvailability(available: [])
        ) {
            closureExecuted = true
        }

        XCTAssertFalse(closureExecuted)
        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertEqual(model.feedbackMessage, "This feature is currently unavailable.")
    }

    // MARK: - Always Free Utilities Contract

    func testUtilitiesIncludingAlarmAndEmergencyGroundingRemainAllowedRegardlessOfEntitlementStatus() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        let utilities: [AppUtility] = [
            .alarm,
            .emergencyGrounding,
            .privacy,
            .legal,
            .support,
            .dataExport,
            .dataDeletion,
            .accountDeletion,
            .purchaseRestoration,
            .subscriptionManagement,
            .refundHelp,
            .accessStatus,
        ]

        // 1. Inactive status
        for utility in utilities {
            XCTAssertTrue(
                model.checkAccess(for: utility),
                "Utility \(utility) must remain 100% accessible when unentitled."
            )
            let presentation = AccessPolicyPresenter(policy: model.accessPolicy).utility(utility)
            XCTAssertEqual(
                presentation.decision,
                .allowed,
                "AccessDecision for \(utility) must always be .allowed."
            )
        }

        // 2. Active status
        await mockService.setEntitlement(.active)
        model.activate()
        await waitForAppModel { model.subscriptionEntitlement.isActive }

        for utility in utilities {
            XCTAssertTrue(
                model.checkAccess(for: utility),
                "Utility \(utility) must remain accessible when entitled."
            )
        }

        // 3. Revoked status
        await mockService.setEntitlement(.revoked)
        model.activate()
        await waitForAppModel { !model.subscriptionEntitlement.isActive }

        for utility in utilities {
            XCTAssertTrue(
                model.checkAccess(for: utility),
                "Utility \(utility) must remain accessible even when revoked."
            )
        }
    }

    // MARK: - Purchase Flow & Error Handling

    func testPurchaseFailureSetsUserFacingErrorMessageWithoutLeakingTechnicalTokens() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        // Simulate purchase failure
        let technicalErrorMessage = "StoreKit.SKErrorDomain Code=0 (raw_token: 0xDEADBEEF, Bearer eyJhbGciOi...)"
        await mockService.setSimulatedPurchaseError(SubscriptionError.purchaseFailed(technicalErrorMessage))

        model.presentPaywall()
        XCTAssertTrue(model.isPaywallPresented)

        await model.purchase(tier: .monthly)

        // Verify paywall remains open, error message is user-facing
        XCTAssertTrue(model.isPaywallPresented)
        guard let errorMsg = model.purchaseErrorMessage else {
            XCTFail("Expected purchaseErrorMessage to be set")
            return
        }

        XCTAssertFalse(errorMsg.isEmpty)
        // Ensure no internal tokens or sensitive prefixes leak
        XCTAssertFalse(errorMsg.contains("eyJ"))
        XCTAssertFalse(errorMsg.contains("0xDEADBEEF"))
        XCTAssertFalse(errorMsg.contains("Bearer"))
        XCTAssertFalse(model.isPurchasing)
    }

    func testPurchasePendingSetsInformationalMessageWithoutError() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        await mockService.setSimulatedOutcome(.pending)
        model.presentPaywall()

        await model.purchase(tier: .annual)

        XCTAssertNil(model.purchaseErrorMessage)
        XCTAssertNotNil(model.purchasePendingMessage)
        XCTAssertTrue(model.isPaywallPresented)
        XCTAssertFalse(model.isPurchasing)
        XCTAssertFalse(model.subscriptionEntitlement.isActive)

        // When later approved through entitlement stream, pending state clears
        model.activate()
        await mockService.setEntitlement(.active)
        await waitForAppModel {
            model.subscriptionEntitlement.isActive && model.purchasePendingMessage == nil
        }
        XCTAssertNil(model.purchasePendingMessage)
    }

    func testDismissPaywallClearsStaleErrorAndPendingMessages() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        await mockService.setSimulatedPurchaseError(SubscriptionError.networkError("offline"))
        model.presentPaywall()
        await model.purchase(tier: .monthly)
        XCTAssertNotNil(model.purchaseErrorMessage)

        model.dismissPaywall()
        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertNil(model.purchaseErrorMessage)

        await mockService.setSimulatedPurchaseError(nil)
        await mockService.setSimulatedOutcome(.pending)
        model.presentPaywall()
        await model.purchase(tier: .annual)
        XCTAssertNotNil(model.purchasePendingMessage)

        model.dismissPaywall()
        XCTAssertNil(model.purchasePendingMessage)
        XCTAssertNil(model.purchaseErrorMessage)
    }

    func testPurchaseCancellationLeavesErrorNilAndPaywallPresented() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        await mockService.setSimulatedOutcome(.userCancelled)
        model.presentPaywall()

        await model.purchase(tier: .annual)

        // Cancellation should not show an error banner
        XCTAssertNil(model.purchaseErrorMessage)
        XCTAssertNil(model.purchasePendingMessage)
        XCTAssertTrue(model.isPaywallPresented)
        XCTAssertFalse(model.isPurchasing)
        XCTAssertFalse(model.subscriptionEntitlement.isActive)
    }

    func testPurchaseSuccessDismissesPaywallAndClearsErrorMessage() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        model.presentPaywall()
        XCTAssertTrue(model.isPaywallPresented)

        // Mock purchase succeeds by default in MockSubscriptionService
        await model.purchase(tier: .annual)

        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertNil(model.purchaseErrorMessage)
        XCTAssertNil(model.purchasePendingMessage)
        XCTAssertFalse(model.isPurchasing)
        XCTAssertTrue(model.subscriptionEntitlement.isActive)
        XCTAssertEqual(model.subscriptionEntitlement.activeTier, .annual)
    }

    // MARK: - Restore Purchases Flow

    func testRestorePurchasesWhenActiveDismissesPaywall() async {
        let activeStatus = SubscriptionEntitlementStatus.lifetime()
        let mockService = MockSubscriptionService(initialStatus: activeStatus)
        let model = makeTestAppModel(subscriptionService: mockService)

        model.presentPaywall()
        XCTAssertTrue(model.isPaywallPresented)

        await model.restorePurchases()

        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertNil(model.purchaseErrorMessage)
        XCTAssertFalse(model.isRestoring)
        XCTAssertTrue(model.subscriptionEntitlement.hasLifetimeAccess)
    }

    func testRestorePurchasesWhenInactiveShowsClearMessage() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        model.presentPaywall()
        await model.restorePurchases()

        XCTAssertTrue(model.isPaywallPresented)
        XCTAssertEqual(model.purchaseErrorMessage, "No active subscription found to restore.")
        XCTAssertFalse(model.isRestoring)
        XCTAssertFalse(model.subscriptionEntitlement.isActive)
    }

    func testRestorePurchasesWhenErrorShowsUserFriendlyMessage() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        await mockService.setSimulatedRestoreError(SubscriptionError.restoreFailed("Network timeout"))

        model.presentPaywall()
        await model.restorePurchases()

        XCTAssertTrue(model.isPaywallPresented)
        XCTAssertEqual(model.purchaseErrorMessage, "Network timeout")
        XCTAssertFalse(model.isRestoring)
    }

    func testRestorePurchasesFromMeProfileSurfacesEmptyAndErrorViaFeedbackMessage() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        XCTAssertFalse(model.isPaywallPresented)
        await model.restorePurchases()

        XCTAssertEqual(model.feedbackMessage, "No active subscription found to restore.")
        XCTAssertNil(model.purchaseErrorMessage)

        model.feedbackMessage = nil
        await mockService.setSimulatedRestoreError(SubscriptionError.restoreFailed("Store unavailable"))
        await model.restorePurchases()

        XCTAssertEqual(model.feedbackMessage, "Store unavailable")
        XCTAssertNil(model.purchaseErrorMessage)

        await mockService.setSimulatedRestoreError(nil)
        await mockService.setEntitlement(.lifetime())
        await model.restorePurchases()

        XCTAssertTrue(model.subscriptionEntitlement.hasLifetimeAccess)
        XCTAssertEqual(model.feedbackMessage, "Your purchases were restored.")
        XCTAssertNil(model.purchaseErrorMessage)
    }

    func testResolveSubscriptionGroupIDReturnsGroupIDOrNilWhenUnavailable() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        let missingGroupID = await model.resolveSubscriptionGroupID()
        XCTAssertNil(missingGroupID)

        await mockService.setSimulatedSubscriptionGroupID("group-from-product")
        let resolvedGroupID = await model.resolveSubscriptionGroupID()
        XCTAssertEqual(resolvedGroupID, "group-from-product")
        XCTAssertEqual(model.subscriptionGroupID, "group-from-product")
    }

    // MARK: - Phase 2: Route, Deep-Link, Alarm & Onboarding Paywall Gating

    func testFreeEmergencySleepSessionAlarmsAndUtilitiesRemainAccessibleWhenUnentitled() throws {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)
        model.setSessionForTesting(profileID: UUID(), userID: UUID())
        model.setLaunchDestinationForTesting(.home)

        // Emergency sleep session & recovery audio
        model.startSleepSession()
        XCTAssertTrue(model.isSleepSessionPresented)
        XCTAssertFalse(model.isPaywallPresented)
        model.endSleepSession()

        try model.openDeepLink(XCTUnwrap(URL(string: "spc://sleep-session")))
        XCTAssertFalse(model.isPaywallPresented)

        try model.openDeepLink(XCTUnwrap(URL(string: "spc://grounding")))
        XCTAssertTrue(model.isSleepSessionPresented)
        XCTAssertFalse(model.isPaywallPresented)
        model.endSleepSession()

        // Alarms and utility routes
        for route in [
            AppRoute.sleepSchedule,
            .alarmHistory,
            .alarmScheduleEditor,
            .dataPrivacy,
            .helpLegal,
            .account,
        ] {
            model.setPath([])
            model.open(route)
            XCTAssertEqual(model.path, [route], "Route \(route) must remain free")
            XCTAssertFalse(model.isPaywallPresented)
        }
    }

    func testPremiumRoutesAndDeepLinksAreGatedWhenUnentitledAndOpenWhenEntitled() async throws {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)
        model.setSessionForTesting(profileID: UUID(), userID: UUID())
        model.setLaunchDestinationForTesting(.home)

        let gatedCases: [(AppRoute, String)] = [
            (.curatedAudioLibrary, "spc://catalog"),
            (.audioLibrary, "spc://audio"),
            (.checkInHistory, "spc://history"),
            (.morningCheckIn, "spc://checkin"),
        ]

        for (route, deepLink) in gatedCases {
            model.setPath([])
            model.dismissPaywall()
            model.open(route)
            XCTAssertTrue(model.path.isEmpty, "Unentitled open(\(route)) must not navigate")
            XCTAssertTrue(model.isPaywallPresented, "Unentitled open(\(route)) must present paywall")
            XCTAssertFalse(model.isMorningCheckInPresented)

            model.dismissPaywall()
            try model.openDeepLink(XCTUnwrap(URL(string: deepLink)))
            XCTAssertTrue(model.path.isEmpty, "Unentitled deep link \(deepLink) must not navigate")
            XCTAssertTrue(model.isPaywallPresented, "Unentitled deep link \(deepLink) must present paywall")
            XCTAssertFalse(model.isMorningCheckInPresented, "spc://checkin must not present check-in before approval")
        }

        // selectCheckIn must also gate .checkInDetail
        let sampleCheckIn = try SubmittedCheckIn(
            id: UUID(),
            profileID: XCTUnwrap(model.profileID),
            reportedForLocalDate: "2026-12-08",
            reportedTimezoneID: "UTC",
            occurrence: .no,
            perceivedIntensity: nil,
            presentState: nil,
            spcOutcome: nil,
            postEpisodeSupport: nil,
            sleepHelpOutcome: .didNotUseIt,
            note: nil,
            createdAt: Date(),
            updatedAt: Date(),
            revision: 1,
            deletedAt: nil
        )
        model.dismissPaywall()
        model.selectCheckIn(sampleCheckIn)
        XCTAssertNil(model.selectedCheckInID)
        XCTAssertTrue(model.isPaywallPresented)
        XCTAssertTrue(model.path.isEmpty)

        // Activate entitlement and verify all gated routes open cleanly
        await mockService.setEntitlement(.active)
        model.activate()
        await waitForAppModel { model.subscriptionEntitlement.isActive }
        model.setLaunchDestinationForTesting(.home)
        model.dismissPaywall()

        for (route, _) in gatedCases {
            model.setPath([])
            model.open(route)
            XCTAssertEqual(model.path, [route])
            XCTAssertFalse(model.isPaywallPresented)
            if route == .morningCheckIn {
                XCTAssertTrue(model.isMorningCheckInPresented)
                model.completeMorningCheckIn()
            }
        }
    }

    func testStopAlarmDoesNotBypassCheckInGatingOrPopPaywallForFreeUsers() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)
        model.setSessionForTesting(profileID: UUID(), userID: UUID())
        model.setLaunchDestinationForTesting(.home)
        model.isAlarmRinging = true

        model.stopAlarm()

        XCTAssertFalse(model.isAlarmRinging)
        XCTAssertFalse(model.isMorningCheckInPresented, "Free user stopping alarm must not bypass check-in gate")
        XCTAssertFalse(model.isPaywallPresented, "Stopping alarm must not abruptly pop up paywall")

        // Entitled user still gets morning check-in on stopAlarm
        await mockService.setEntitlement(.active)
        model.activate()
        await waitForAppModel { model.subscriptionEntitlement.isActive }
        model.setLaunchDestinationForTesting(.home)
        model.isAlarmRinging = true

        model.stopAlarm()

        XCTAssertFalse(model.isAlarmRinging)
        XCTAssertTrue(model.isMorningCheckInPresented)
        XCTAssertFalse(model.isPaywallPresented)
    }

    func testEndOfOnboardingPaywallTriggersOnceForFreeUserAndNeverOnLaterScheduleEdits() async throws {
        let session = Phase1BFixture.session(userID: UUID())
        let storeNamespace = "test-paywall-free-\(UUID().uuidString)"
        let store = makeTestPhase1Store(namespace: storeNamespace)
        _ = try await store.resume(session: session)
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let analytics = SpyUsageAnalyticsRecorder()
        let model = makeTestAppModel(
            authService: ScriptedOAuthSessionService(restoreResult: .fresh(session)),
            store: store,
            subscriptionService: mockService,
            analytics: analytics
        )
        model.activate()
        await waitForAppModel { model.profileID != nil }
        model.answer(frequency: .weekly)
        await waitForAppModel { model.launchDestination == .question(.postEpisodeFeeling) }
        model.answer(feeling: .awakeScared)
        await waitForAppModel { model.launchDestination == .question(.calmingPersonContext) }
        model.answer(context: .alone)
        await waitForAppModel { model.persona != nil && model.launchDestination == .personalAudio }
        model.setLaunchDestinationForTesting(.sleepSchedule)

        // Saving the schedule transitions directly to the full-page plan step.
        model.saveSleepSchedule(SleepSchedule.defaultValue, requestPermission: false)
        await waitForAppModel { model.launchDestination == .chooseYourPlan }

        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertFalse(model.hasPresentedOnboardingPaywall)
        XCTAssertFalse(analytics.events.contains { $0.event == .paywallViewed })
        model.onboardingPlanAppeared()
        model.onboardingPlanAppeared()
        XCTAssertEqual(analytics.events.filter { $0.event == .paywallViewed }.count, 1)
        XCTAssertTrue(model.hasPresentedOnboardingPaywall)
        XCTAssertTrue(
            analytics.events.contains(
                SpyUsageAnalyticsRecorder.TrackedEvent(
                    event: .paywallViewed,
                    parameters: ["source": "onboarding"]
                )
            )
        )

        model.skipOnboardingPlan()
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertEqual(model.launchDestination, .home)

        // Later schedule edits from Home do not trigger another offer.
        var editedSchedule = SleepSchedule.defaultValue
        editedSchedule.wakeHour = 8
        model.saveSleepSchedule(editedSchedule, requestPermission: false)
        await waitForAppModel { model.sleepSchedule.wakeHour == 8 }

        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertEqual(model.launchDestination, .home)

        // A newly constructed model resumes this completed profile at Home and does not repeat.
        let relaunchedModel = makeTestAppModel(
            authService: ScriptedOAuthSessionService(restoreResult: .fresh(session)),
            store: makeTestPhase1Store(namespace: storeNamespace),
            subscriptionService: mockService
        )
        relaunchedModel.activate()
        await waitForAppModel { relaunchedModel.profileID != nil }
        XCTAssertEqual(relaunchedModel.profileID, model.profileID)
        XCTAssertEqual(relaunchedModel.launchDestination, .home)
        var relaunchedEdit = editedSchedule
        relaunchedEdit.wakeHour = 7
        relaunchedModel.saveSleepSchedule(relaunchedEdit, requestPermission: false)
        await waitForAppModel { relaunchedModel.sleepSchedule.wakeHour == 7 }

        XCTAssertEqual(relaunchedModel.launchDestination, .home)
        XCTAssertFalse(relaunchedModel.isPaywallPresented)
        XCTAssertTrue(relaunchedModel.hasPresentedOnboardingPaywall)
    }

    func testEndOfOnboardingPaywallIsSkippedWhenAlreadyEntitled() async throws {
        let session = Phase1BFixture.session(userID: UUID())
        let store = makeTestPhase1Store(namespace: "test-paywall-entitled-\(UUID().uuidString)")
        _ = try await store.resume(session: session)
        let mockService = MockSubscriptionService(initialStatus: .active)
        let model = makeTestAppModel(
            authService: ScriptedOAuthSessionService(restoreResult: .fresh(session)),
            store: store,
            subscriptionService: mockService
        )
        model.activate()
        await waitForAppModel { model.subscriptionEntitlement.isActive && model.profileID != nil }

        model.setLaunchDestinationForTesting(.sleepSchedule)

        model.saveSleepSchedule(SleepSchedule.defaultValue, requestPermission: false)
        await waitForAppModel { model.launchDestination == .home }

        XCTAssertFalse(model.isPaywallPresented)
    }
}

// MARK: - MockSubscriptionService Test Helpers

extension MockSubscriptionService {
    func setSimulatedPurchaseError(_ error: Error?) {
        self.simulatedPurchaseError = error
    }

    func setSimulatedOutcome(_ outcome: PurchaseOutcome?) {
        self.simulatedOutcome = outcome
    }

    func setSimulatedRestoreError(_ error: Error?) {
        self.simulatedRestoreError = error
    }

    func setSimulatedSubscriptionGroupID(_ groupID: String?) {
        self.simulatedSubscriptionGroupID = groupID
    }
}
