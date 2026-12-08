import Foundation

nonisolated enum LegalSupport {
    static let founderName = "Preshit Rakshe"
    static let supportEmail = "founder@sleepparalysis.app"

    static let privacyURL = requiredURL("https://sleepparalysis.app/privacy")
    static let termsURL = requiredURL("https://sleepparalysis.app/terms")
    static let supportURL = requiredURL("https://sleepparalysis.app/support")
    static let accountDeletionURL = requiredURL("https://sleepparalysis.app/delete-account")
    static let manageSubscriptionsURL = requiredURL("https://apps.apple.com/account/subscriptions")
    static let refundHelpURL = requiredURL("https://reportaproblem.apple.com")
    static let supportEmailURL = requiredURL("mailto:\(supportEmail)")

    private static func requiredURL(_ value: String) -> URL {
        guard let url = URL(string: value) else {
            preconditionFailure("Invalid legal URL: \(value)")
        }
        return url
    }
}

nonisolated enum HelpLegalCopy {
    static let productBoundary =
        "Sleep Paralysis Companion is a nonmedical wellness companion. " +
        "It does not diagnose, detect, monitor, predict, " +
        "prevent, or treat sleep paralysis and is not an emergency service."

    static let manualEpisodeBoundary =
        "Every episode action and check-in is started by you. " +
        "The app never automatically infers an episode."

    static let personalAudioBoundary = "Personal audio remains on this device."

    static let notificationBoundary = "Notification reminders are ordinary reminders, not guaranteed alarms."

    static let emergencyBoundary =
        "Use the emergency and support resources available in your location. " +
        "Sleep Paralysis Companion does not contact emergency services."

    static let subscriptionOwnershipNotice =
        "Subscriptions are managed by your Apple ID. Deleting your app account or local data " +
        "does not automatically cancel an active App Store subscription."

    static let billingAndRefundSummary =
        "Subscriptions, free trials, and cancellations are managed through your Apple ID. " +
        "Apple handles all App Store billing and refund requests."
}
