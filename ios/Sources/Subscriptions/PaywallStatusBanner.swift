import SwiftUI

struct PaywallStatusBanner: View {
    struct Style {
        static let pending = Self(
            symbol: "clock.badge.checkmark",
            symbolColor: HomeScreenPalette.iconTint,
            background: HomeScreenPalette.iconBackground,
            border: HomeScreenPalette.blueBorder,
            dismissLabel: "Dismiss pending status",
            identifier: "paywall.pendingMessage"
        )

        static let error = Self(
            symbol: "exclamationmark.triangle.fill",
            symbolColor: .red,
            background: Color.red.opacity(0.18),
            border: Color.red.opacity(0.45),
            dismissLabel: "Dismiss error",
            identifier: "paywall.errorMessage"
        )

        let symbol: String
        let symbolColor: Color
        let background: Color
        let border: Color
        let dismissLabel: String
        let identifier: String
    }

    let text: String
    let style: Style
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: style.symbol)
                .foregroundStyle(style.symbolColor)
            Text(text)
                .font(AppTypographyRole.footnote)
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(HomeScreenPalette.textSecondary)
            }
            .frame(minWidth: 32, minHeight: 32)
            .accessibilityLabel(style.dismissLabel)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(style.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(style.border, lineWidth: 1)
        }
        .accessibilityIdentifier(style.identifier)
    }
}
