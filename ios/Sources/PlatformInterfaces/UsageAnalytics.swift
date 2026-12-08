import Foundation
import PostHog

nonisolated enum UsageAnalyticsEvent: String, CaseIterable, Sendable {
    case appOpened = "app_opened"
    case recordingPlayed = "recording_played"
    case dailyCheckInSubmitted = "daily_checkin_submitted"
    case sleepSessionStarted = "sleep_session_started"
    case sleepSessionEnded = "sleep_session_ended"
    case alarmToggled = "alarm_toggled"
    case alarmSaved = "alarm_saved"
    case alarmTriggered = "alarm_triggered"
    case alarmSnoozed = "alarm_snoozed"
    case alarmStopped = "alarm_stopped"
    case paywallViewed = "paywall_viewed"
    case purchaseStarted = "purchase_started"
    case purchaseSucceeded = "purchase_succeeded"
    case purchaseFailed = "purchase_failed"
    case restoreTapped = "restore_tapped"
}

nonisolated protocol UsageAnalyticsRecording: Sendable {
    func identify(userID: UUID?)
    func track(_ event: UsageAnalyticsEvent, parameters: [String: String])
}

extension UsageAnalyticsRecording {
    func track(_ event: UsageAnalyticsEvent) {
        track(event, parameters: [:])
    }
}

nonisolated struct NoOpUsageAnalyticsRecorder: UsageAnalyticsRecording {
    func identify(userID _: UUID?) {}

    func track(_: UsageAnalyticsEvent, parameters _: [String: String]) {}
}

final nonisolated class PostHogUsageAnalyticsRecorder: UsageAnalyticsRecording {
    let apiKey: String
    let host: String

    init(apiKey: String, host: String) {
        self.apiKey = apiKey
        self.host = host
        let config = PostHogConfig(projectToken: apiKey, host: host)
        config.captureApplicationLifecycleEvents = false
        config.captureScreenViews = false
        config.enableSwizzling = false
        config.capturePushNotificationSubscriptions = false
        config.capturePushNotificationOpened = false
        config.preloadFeatureFlags = false
        config.sendFeatureFlagEvent = false
        config.personProfiles = .identifiedOnly
        config.sessionReplay = false
        config.captureElementInteractions = false
        config.captureSwiftUIElementInteractions = false
        config.debug = false
        PostHogSDK.shared.setup(config)
    }

    func identify(userID: UUID?) {
        if let userID {
            PostHogSDK.shared.identify(userID.uuidString)
        } else {
            PostHogSDK.shared.reset()
        }
    }

    func track(_ event: UsageAnalyticsEvent, parameters: [String: String]) {
        PostHogSDK.shared.capture(event.rawValue, properties: parameters)
    }
}
