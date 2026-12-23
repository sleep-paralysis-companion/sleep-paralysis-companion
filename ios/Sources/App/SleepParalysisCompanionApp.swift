import SwiftUI

@main
struct SleepParalysisCompanionApp: App {
    @State private var model = AppCompositionRoot.makeModel()

    var body: some Scene {
        WindowGroup {
            #if DEBUG && SPC_ENV_DEVELOPMENT && targetEnvironment(simulator)
                if let fixture = UITestMeReminderFixture.current {
                    AppRootView(model: model)
                        .environment(\.openURL, OpenURLAction { url in
                            do {
                                try fixture.recordSettingsOpen(url)
                                return .handled
                            } catch {
                                return .discarded
                            }
                        })
                } else {
                    AppRootView(model: model)
                }
            #else
                AppRootView(model: model)
            #endif
        }
    }
}
