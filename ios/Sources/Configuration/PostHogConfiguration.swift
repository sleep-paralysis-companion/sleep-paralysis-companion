import Foundation
import PostHog

enum PostHogBootstrap {
    static func setup() {
        guard let projectToken = configuredValue(for: "PostHogProjectToken", variable: "POSTHOG_PROJECT_TOKEN"),
              let host = configuredValue(for: "PostHogHost", variable: "POSTHOG_HOST")
        else {
            return
        }

        let config = PostHogConfig(projectToken: projectToken, host: host)
        config.errorTrackingConfig.autoCapture = true
        config.logs.serviceName = "sleep-paralysis-companion-ios"
        PostHogSDK.shared.setup(config)
        PostHogAppLogger.appLaunchCompleted()
    }

    private static func configuredValue(for key: String, variable: String) -> String? {
        let value = ProcessInfo.processInfo.environment[variable]
            ?? Bundle.main.object(forInfoDictionaryKey: key) as? String
        guard let value, !value.isEmpty, !value.hasPrefix("$(") else {
            #if DEBUG
                assertionFailure("\(variable) variable required by PostHog is missing or un-configured, this causes events to be silently missed. This error stops appearing once \(variable) is configured")
            #endif
            return nil
        }

        return value
    }
}
