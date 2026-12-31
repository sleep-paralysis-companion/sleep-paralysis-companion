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
    @State private var sessions = AccountSessionRoot(model: AppCompositionRoot.makeModel())

    private var model: AppModel {
        sessions.current
    }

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

/// One observable root for every scene. A signed-out model never becomes the
/// next account's signed-in model. Late callbacks retain only the retired model.
@MainActor
@Observable
final class AccountSessionRoot {
    private(set) var current: AppModel
    private let primary: IntegratedPhase1Store

    init(model: AppModel) {
        current = model
        primary = model.store
        model.accountRoot = self
    }

    func selectedStore() throws -> IntegratedPhase1Store {
        let location = try primary.location.selectedLocation()
        return location.accountFolder == nil ? primary : primary.sibling(at: location)
    }

    func destination(for userID: UUID) async throws -> IntegratedPhase1Store {
        let owner = try await primary.linkedOwner()
        if owner == userID {
            return primary
        }
        let destination = primary.location.scoped(to: userID)
        // An existing secondary account remains secondary even if the original
        // owner has subsequently deleted its own local data.
        if try destination.databaseExists() || owner != nil {
            return primary.sibling(at: destination)
        }
        return primary
    }

    func select(_ store: IntegratedPhase1Store) throws {
        try primary.location.select(store.location)
    }

    func replace(_ model: AppModel, with replacement: AppModel) {
        guard current === model else { return }
        replacement.accountRoot = self
        current = replacement
    }
}
