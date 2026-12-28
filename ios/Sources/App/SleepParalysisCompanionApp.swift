import SwiftUI

#if DEBUG && SPC_ENV_DEVELOPMENT && targetEnvironment(simulator)
    private enum UITestAX3XLLayoutFixture {
        static var isEnabled: Bool {
            let environment = ProcessInfo.processInfo.environment
            guard environment["SPC_UI_TEST_REQUIRE_AX3XL_LAYOUT"] == "1",
                  let namespace = environment["SPC_LOCAL_STORE_NAMESPACE"],
                  UUID(uuidString: namespace) != nil
            else {
                return false
            }
            return true
        }
    }
#endif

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
                } else if UITestAX3XLLayoutFixture.isEnabled {
                    AppRootView(model: model)
                        .environment(\.dynamicTypeSize, .accessibility5)
                } else {
                    AppRootView(model: model)
                }
            #else
                AppRootView(model: model)
            #endif
        }
    }
}
