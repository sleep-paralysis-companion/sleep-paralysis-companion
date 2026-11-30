import PostHog

enum PostHogAppLogger {
    static func appLaunchCompleted() {
        PostHogSDK.shared.logger?.info("app_launch_completed")
    }

    static func sleepSessionStarted(mode: String) {
        PostHogSDK.shared.logger?.info("sleep_session_started", attributes: ["mode": mode])
    }

    static func sleepSessionEnded() {
        PostHogSDK.shared.logger?.info("sleep_session_ended")
    }
}
