import StoreKit
import SwiftUI

private struct ManageSubscriptionsSheetModifier: ViewModifier {
    @Binding var isPresented: Bool
    let subscriptionGroupID: String?

    func body(content: Content) -> some View {
        content.background {
            if let subscriptionGroupID, !subscriptionGroupID.isEmpty {
                Color.clear
                    .manageSubscriptionsSheet(
                        isPresented: $isPresented,
                        subscriptionGroupID: subscriptionGroupID
                    )
            }
        }
    }
}

extension View {
    /// Presents StoreKit's native subscription management sheet when a valid
    /// subscription group identifier is available.
    func spcManageSubscriptionsSheet(
        isPresented: Binding<Bool>,
        subscriptionGroupID: String?
    ) -> some View {
        modifier(
            ManageSubscriptionsSheetModifier(
                isPresented: isPresented,
                subscriptionGroupID: subscriptionGroupID
            )
        )
    }
}
