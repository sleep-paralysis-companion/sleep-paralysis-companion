import SafariServices
import SwiftUI

struct IdentifiableLegalURL: Identifiable, Sendable {
    let url: URL
    var id: String {
        url.absoluteString
    }
}

struct SafariSheetView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context _: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_: SFSafariViewController, context _: Context) {}
}
