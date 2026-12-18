import SwiftUI
import UIKit

/// Enables the native iOS edge swipe-to-back gesture (`interactivePopGestureRecognizer`)
/// across all screens pushed within a `NavigationStack`, even when the navigation bar
/// or back button is hidden.
@MainActor
public struct NativeBackGestureEnabler: UIViewControllerRepresentable {
    let shouldBegin: (@MainActor () -> Bool)?

    public init(shouldBegin: (@MainActor () -> Bool)? = nil) {
        self.shouldBegin = shouldBegin
    }

    public func makeUIViewController(context: Context) -> NativeBackGestureController {
        NativeBackGestureController(coordinator: context.coordinator)
    }

    public func updateUIViewController(_ uiViewController: NativeBackGestureController, context: Context) {
        context.coordinator.shouldBegin = shouldBegin
        uiViewController.configureNavigationController()
    }

    public func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator()
        coordinator.shouldBegin = shouldBegin
        return coordinator
    }

    @MainActor
    public final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var navigationController: UINavigationController?
        var shouldBegin: (@MainActor () -> Bool)?

        var isTransitioning: Bool {
            guard let navigationController else { return false }
            return navigationController.transitionCoordinator != nil
                || navigationController.topViewController?.transitionCoordinator != nil
        }

        func attach(to navigationController: UINavigationController) {
            self.navigationController = navigationController
            navigationController.interactivePopGestureRecognizer?.isEnabled = true
            navigationController.interactivePopGestureRecognizer?.delegate = self
        }

        public func gestureRecognizerShouldBegin(_: UIGestureRecognizer) -> Bool {
            guard let navigationController else { return false }

            // 1. Root Controller Freeze Prevention:
            // Strictly verify viewControllers.count > 1.
            // If count <= 1, returning true causes UIKit to enter a broken pop state and freeze the app.
            guard navigationController.viewControllers.count > 1 else {
                return false
            }

            // 2. In-Flight Transition Guard:
            // Prevent triggering an interactive pop while a transition animation is already in progress.
            guard !isTransitioning else {
                return false
            }

            return shouldBegin?() ?? true
        }

        public func gestureRecognizer(
            _: UIGestureRecognizer,
            shouldBeRequiredToFailBy _: UIGestureRecognizer
        ) -> Bool {
            // 3. Gesture Priority:
            // Ensure edge swipes are not swallowed by child horizontal ScrollViews, carousels, or sliders.
            true
        }

        public func gestureRecognizer(
            _: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}

@MainActor
public final class NativeBackGestureController: UIViewController {
    private let coordinator: NativeBackGestureEnabler.Coordinator

    init(coordinator: NativeBackGestureEnabler.Coordinator) {
        self.coordinator = coordinator
        super.init(nibName: nil, bundle: nil)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        configureNavigationController()
    }

    override public func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        configureNavigationController()
    }

    override public func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        configureNavigationController()
    }

    func configureNavigationController() {
        guard let navigationController = findNavigationController() else { return }
        coordinator.attach(to: navigationController)
    }

    private func findNavigationController() -> UINavigationController? {
        if let nav = navigationController {
            return nav
        }
        var current: UIViewController? = parent
        while let parentVC = current {
            if let nav = parentVC as? UINavigationController ?? parentVC.navigationController {
                return nav
            }
            current = parentVC.parent
        }
        return nil
    }
}

public struct NativeBackGestureModifier: ViewModifier {
    let shouldBegin: (@MainActor () -> Bool)?

    public init(shouldBegin: (@MainActor () -> Bool)? = nil) {
        self.shouldBegin = shouldBegin
    }

    public func body(content: Content) -> some View {
        content
            .background(NativeBackGestureEnabler(shouldBegin: shouldBegin))
    }
}

public extension View {
    func enableNativeBackGesture(shouldBegin: (@MainActor () -> Bool)? = nil) -> some View {
        modifier(NativeBackGestureModifier(shouldBegin: shouldBegin))
    }
}
