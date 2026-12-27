@testable import SleepParalysisCompanion
import SwiftUI
import UIKit
import XCTest

/// Host the real controls without launching providers, system shares or device services.
@MainActor
final class Auth41ScreenTests: XCTestCase {
    func testCompactShellScreens() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        window.rootViewController = container
        window.isHidden = false
        defer { window.isHidden = true }
        for dark in [false, true] {
            window.overrideUserInterfaceStyle = dark ? .dark : .light
            for large in [false, true] {
                let style = (dark ? "dark" : "light") + (large ? "-ax" : "-default")
                for page in ["chooser", "busy", "home", "me", "shield"] {
                    let model = makeTestAppModel(isolatedPresentation: true)
                    model.setLaunchDestinationForTesting(.home)
                    model.selectTab(page == "me" ? .me : .home)
                    let view = surface(page, model: model)
                        .font(AppTypographyRole.body)
                        .tint(AppColorRole.accent)
                        .environment(\.dynamicTypeSize, large ? .accessibility2 : .large)
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let host = UIHostingController(rootView: view)
                    container.addChild(host)
                    let canvas = try XCTUnwrap(host.view)
                    canvas.frame = CGRect(x: 0, y: 80, width: 375, height: 667)
                    container.view.addSubview(canvas)
                    host.didMove(toParent: container)
                    defer {
                        host.willMove(toParent: nil)
                        canvas.removeFromSuperview()
                        host.removeFromParent()
                    }
                    window.layoutIfNeeded()
                    try capture(canvas, name: page + "-" + style)
                    if page == "me" {
                        let scroll = try XCTUnwrap(scrollView(in: canvas))
                        let offset = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset
                            .bottom
                        XCTAssertGreaterThan(offset, 100)
                        scroll.setContentOffset(CGPoint(x: 0, y: max(0, offset - 100)), animated: false)
                        try capture(canvas, name: "logout-" + style)
                    }
                }
            }
        }
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height {
            return scroll
        }
        for child in view.subviews {
            if let scroll = scrollView(in: child) {
                return scroll
            }
        }
        return nil
    }

    private func capture(_ view: UIView, name: String) throws {
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let data = UIGraphicsImageRenderer(bounds: view.bounds, format: format).pngData { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        XCTAssertFalse(data.isEmpty)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = "shell-" + name + ".png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @ViewBuilder
    private func surface(_ page: String, model: AppModel) -> some View {
        switch page {
        case "chooser", "busy":
            FigmaAuthenticationView(
                state: page == "busy" ? .processing(.google) : .ready,
                accessState: .signedOut,
                savedAccountHint: .empty,
                feedback: nil,
                isConfigured: true,
                signIn: { _ in XCTFail("Unexpected provider launch") }
            )
        case "shield":
            SessionShieldView()
        default:
            AppTabShellView(model: model)
        }
    }
}
