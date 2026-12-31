import SwiftUI
import UIKit

/// Provider-first account entry and recovery surface (AUTH-2).
///
/// Renders a single flexible layout for fresh and returning entries without a
/// fixed scaled canvas. Displays recovery hints derived strictly from the
/// persisted account binding — never from a rejected candidate — and keeps
/// both Apple and Google accessible without offering unsafe account resets.
struct FigmaAuthenticationView: View {
    let state: AuthenticationPresentationState
    let accessState: AccountAccessState
    let savedAccountHint: SavedAccountEntryHint
    let feedback: String?
    let isConfigured: Bool
    let signIn: (AuthenticationProvider) -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AccessibilityFocusState private var isMessageFocused: Bool

    @State private var localMessage: String?
    @State private var tapInFlight = false
    @State private var lastAnnouncedKey: String?

    var body: some View {
        ZStack {
            AuthenticationSkyBackdrop()

            GeometryReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        Spacer(minLength: dynamicTypeSize.isAccessibilitySize ? 20 : 40)

                        MoonMark(size: dynamicTypeSize.isAccessibilitySize ? 84 : 108)
                            .padding(.bottom, dynamicTypeSize.isAccessibilitySize ? 24 : 32)

                        headingBlock
                            .padding(.bottom, dynamicTypeSize.isAccessibilitySize ? 28 : 36)

                        providerButtons
                            .padding(.bottom, 16)

                        messageSlot
                            .padding(.bottom, 20)

                        Spacer(minLength: 24)

                        policyBlock
                            .padding(.bottom, 12)
                    }
                    .padding(.horizontal, horizontalPadding)
                    .padding(.vertical, 16)
                    .frame(maxWidth: 440, alignment: .leading)
                    .frame(minHeight: proxy.size.height, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .preferredColorScheme(.dark)
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: state) { _, newState in
            if case .processing = newState {
                return
            }
            tapInFlight = false
            announceOutcomeIfNeeded()
        }
        .onChange(of: feedback) { _, _ in
            announceOutcomeIfNeeded()
        }
        .onChange(of: localMessage) { _, _ in
            announceOutcomeIfNeeded()
        }
        .onAppear {
            announceOutcomeIfNeeded()
        }
    }

    private var horizontalPadding: CGFloat {
        dynamicTypeSize.isAccessibilitySize ? 20 : 28
    }

    private var isReturning: Bool {
        savedAccountHint.hasSavedProfile
            || accessState == .wrongAccount
            || state == .sessionExpired
    }

    private var isMismatch: Bool {
        accessState == .wrongAccount
    }

    private var prefersGoogleRecovery: Bool {
        isMismatch && savedAccountHint.provider == .google
    }

    private var processingProvider: AuthenticationProvider? {
        if case let .processing(provider) = state {
            return provider
        }
        return nil
    }

    private var isBusy: Bool {
        processingProvider != nil || tapInFlight
    }

    private var headingTitle: String {
        isReturning ? "Welcome back" : "Welcome"
    }

    private var headingSubtitle: String {
        isReturning
            ? "Sign in to reopen your data or use another account."
            : "Continue with Apple or Google to sign in or create an account."
    }

    private var visibleMessage: String? {
        if let localMessage {
            return localMessage
        }
        if let feedback {
            return feedback
        }
        switch state {
        case .configurationRequired:
            return "Provider sign-in will be available once configuration is complete."
        case .sessionExpired:
            return "Your session ended. Sign in again with the account you used on this iPhone."
        case .cancelled:
            return "Sign-in was cancelled. Try again when you're ready."
        case .ready, .processing, .failed:
            return nil
        }
    }

    private var messageIsError: Bool {
        // Cancellation stays neutral even when the access state still
        // records a mismatch (AUTH-2.1): the calm retry hint is preserved
        // separately, and only genuine failures render as errors.
        if state == .cancelled {
            return false
        }
        return state == .failed || isMismatch || state == .sessionExpired
    }

    private var secondaryTextColor: Color {
        colorSchemeContrast == .increased
            ? Color.white.opacity(0.92)
            : AuthenticationPalette.secondaryText
    }

    private var headingBlock: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(headingTitle)
                .font(AppFont.latoBold(size: 32, relativeTo: .largeTitle))
                .tracking(-0.5)
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            Text(headingSubtitle)
                .font(AppFont.inter(size: 16, relativeTo: .body, weight: .medium))
                .foregroundStyle(secondaryTextColor)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var providerButtons: some View {
        VStack(spacing: 14) {
            AuthenticationProviderButton(
                provider: .google,
                title: googleButtonTitle,
                accessibilityLabelText: googleAccessibilityLabel,
                isPrimaryRecovery: prefersGoogleRecovery,
                isActiveProcessing: processingProvider == .google,
                isDisabled: isBusy,
                highContrast: colorSchemeContrast == .increased,
                action: { chooseProvider(.google) }
            )

            AuthenticationProviderButton(
                provider: .apple,
                title: appleButtonTitle,
                accessibilityLabelText: "Continue with Apple",
                isPrimaryRecovery: false,
                isActiveProcessing: processingProvider == .apple,
                isDisabled: isBusy,
                highContrast: colorSchemeContrast == .increased,
                action: { chooseProvider(.apple) }
            )
        }
    }

    private var googleButtonTitle: String {
        if processingProvider == .google {
            return "Signing in with Google…"
        }
        return prefersGoogleRecovery ? "Choose Google account" : "Continue with Google"
    }

    private var googleAccessibilityLabel: String {
        prefersGoogleRecovery ? "Choose Google account" : "Continue with Google"
    }

    private var appleButtonTitle: String {
        processingProvider == .apple ? "Signing in with Apple…" : "Continue with Apple"
    }

    private var messageSlot: some View {
        ZStack(alignment: .topLeading) {
            if let message = visibleMessage {
                AuthenticationInlineMessage(
                    message: message,
                    isError: messageIsError,
                    highContrast: colorSchemeContrast == .increased
                )
                .accessibilityFocused($isMessageFocused)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
    }

    private var policyBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("By continuing, you agree to our")
                .font(AppFont.inter(size: 13, relativeTo: .footnote))
                .foregroundStyle(secondaryTextColor)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    termsLink
                    Text("and")
                        .font(AppFont.inter(size: 13, relativeTo: .footnote))
                        .foregroundStyle(secondaryTextColor)
                    privacyLink
                }
                VStack(alignment: .leading, spacing: 0) {
                    termsLink
                    privacyLink
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var termsLink: some View {
        Link("Terms of Service", destination: LegalSupport.termsURL)
            .font(AppFont.inter(size: 13, relativeTo: .footnote, weight: .semibold))
            .foregroundStyle(
                colorSchemeContrast == .increased ? Color.white : AuthenticationPalette.link
            )
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityIdentifier("authentication.terms")
            .accessibilityLabel("Terms of Service")
    }

    private var privacyLink: some View {
        Link("Privacy Policy", destination: LegalSupport.privacyURL)
            .font(AppFont.inter(size: 13, relativeTo: .footnote, weight: .semibold))
            .foregroundStyle(
                colorSchemeContrast == .increased ? Color.white : AuthenticationPalette.link
            )
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityIdentifier("authentication.privacy")
            .accessibilityLabel("Privacy Policy")
    }

    private func chooseProvider(_ provider: AuthenticationProvider) {
        guard !isBusy else { return }
        guard isConfigured else {
            localMessage = "Provider sign-in will be available once configuration is complete."
            return
        }
        tapInFlight = true
        localMessage = nil
        lastAnnouncedKey = nil
        signIn(provider)
    }

    private func announceOutcomeIfNeeded() {
        guard processingProvider == nil, let message = visibleMessage else {
            return
        }
        let key = "\(String(describing: state))|\(message)"
        guard lastAnnouncedKey != key else { return }
        lastAnnouncedKey = key
        if messageIsError || state == .cancelled {
            isMessageFocused = true
        }
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

private struct AuthenticationProviderButton: View {
    let provider: AuthenticationProvider
    let title: String
    let accessibilityLabelText: String
    let isPrimaryRecovery: Bool
    let isActiveProcessing: Bool
    let isDisabled: Bool
    let highContrast: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    if isActiveProcessing {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                            .accessibilityHidden(true)
                            .transition(.identity)
                    } else {
                        providerMark
                            .accessibilityHidden(true)
                            .transition(.identity)
                    }
                }
                .frame(width: 22, height: 22)
                .animation(nil, value: isActiveProcessing)

                Text(title)
                    .font(AppFont.inter(size: 17, relativeTo: .headline, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(foregroundColor)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(backgroundStyle)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .overlay {
                RoundedRectangle(cornerRadius: 20)
                    .stroke(borderColor, lineWidth: highContrast || isActiveProcessing ? 1.5 : 1)
            }
        }
        .buttonStyle(AuthenticationButtonStyle())
        .opacity(isDisabled && !isActiveProcessing ? 0.56 : 1)
        .disabled(isDisabled)
        .accessibilityIdentifier("authentication.\(provider.rawValue)")
        .accessibilityLabel(isActiveProcessing ? title : accessibilityLabelText)
        .accessibilityHint(accessibilityHintText)
    }

    private var accessibilityHintText: String {
        if isPrimaryRecovery {
            return "Opens Google account selection to retry signing in."
        }
        return "Signs in with \(provider == .google ? "Google" : "Apple")."
    }

    private var foregroundColor: Color {
        if provider == .apple || isPrimaryRecovery {
            return .white
        }
        return highContrast ? .white : Color.white.opacity(0.92)
    }

    private var backgroundStyle: AnyShapeStyle {
        if isPrimaryRecovery {
            return AnyShapeStyle(
                LinearGradient(
                    colors: [AuthenticationPalette.actionStart, AuthenticationPalette.actionEnd],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
        }
        if provider == .apple {
            return AnyShapeStyle(Color.black)
        }
        return AnyShapeStyle(AuthenticationPalette.controlFill)
    }

    private var borderColor: Color {
        if highContrast {
            return .white.opacity(0.88)
        }
        if isActiveProcessing || isPrimaryRecovery {
            return Color.white.opacity(0.40)
        }
        return provider == .apple ? Color.white.opacity(0.24) : AuthenticationPalette.controlStroke
    }

    @ViewBuilder
    private var providerMark: some View {
        switch provider {
        case .google:
            Image(decorative: "GoogleGLogo", bundle: .main)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 19, height: 19)
        case .apple:
            Image(systemName: "apple.logo")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.white)
        }
    }
}

private struct AuthenticationButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.90 : 1)
    }
}

private struct AuthenticationInlineMessage: View {
    let message: String
    let isError: Bool
    let highContrast: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if isError {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AuthenticationPalette.errorTint)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
            }
            Text(message)
                .font(AppFont.inter(size: 14, relativeTo: .subheadline))
                .foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(isError ? AuthenticationPalette.errorFill : Color.white.opacity(0.06))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .stroke(
                    isError ? AuthenticationPalette.errorStroke : borderColor,
                    lineWidth: highContrast ? 1.5 : 1
                )
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("authentication.message")
    }

    private var textColor: Color {
        highContrast ? .white : (isError ? Color.white.opacity(0.95) : AuthenticationPalette.secondaryText)
    }

    private var borderColor: Color {
        highContrast ? Color.white.opacity(0.75) : Color.white.opacity(0.12)
    }
}

private struct AuthenticationSkyBackdrop: View {
    // Decorative star data kept as x/y/radius/color tuples for readability.
    // swiftlint:disable:next large_tuple
    private let stars: [(CGFloat, CGFloat, CGFloat, Color)] = [
        (42, 15, 2.0, AuthenticationPalette.starPurple), (151, 20, 2.4, .white.opacity(0.32)),
        (227, 8, 1.9, AuthenticationPalette.starPurple), (406, 19, 2.2, AuthenticationPalette.starPurple),
        (90, 64, 1.8, AuthenticationPalette.starPurple), (319, 75, 1.5, AuthenticationPalette.starBlue),
        (33, 225, 1.6, AuthenticationPalette.starBlue), (391, 123, 1.5, AuthenticationPalette.starBlue),
        (302, 210, 1.6, AuthenticationPalette.starBlue), (377, 468, 1.7, AuthenticationPalette.starPurple),
        (34, 879, 1.1, AuthenticationPalette.starBlue), (188, 876, 2.4, .white.opacity(0.28)),
        (378, 897, 1.1, AuthenticationPalette.starBlue),
    ]

    var body: some View {
        GeometryReader { proxy in
            let xScale = proxy.size.width / 430
            let yScale = proxy.size.height / 932
            ZStack {
                LinearGradient(
                    colors: [AuthenticationPalette.background, Color(red: 0.016, green: 0.008, blue: 0.11)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                ForEach(Array(stars.enumerated()), id: \.offset) { _, star in
                    Circle()
                        .fill(star.3)
                        .frame(width: star.2 * 2, height: star.2 * 2)
                        .position(x: star.0 * xScale, y: star.1 * yScale)
                }
                AuthenticationConstellation()
                    .stroke(AuthenticationPalette.constellation, lineWidth: 1)
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

private nonisolated struct AuthenticationConstellation: Shape {
    func path(in rect: CGRect) -> Path {
        let xScale = rect.width / 430
        let yScale = rect.height / 932
        var path = Path()
        // Kept in the upper-right sky so lines never cross heading text.
        path.move(to: CGPoint(x: 278 * xScale, y: 120 * yScale))
        path.addLine(to: CGPoint(x: 342 * xScale, y: 92 * yScale))
        path.addLine(to: CGPoint(x: 388 * xScale, y: 148 * yScale))
        path.addLine(to: CGPoint(x: 356 * xScale, y: 214 * yScale))
        return path
    }
}

private enum AuthenticationPalette {
    static let background = Color(red: 0.015, green: 0.005, blue: 0.10)
    static let controlFill = Color(red: 0.09, green: 0.06, blue: 0.22).opacity(0.94)
    static let controlStroke = Color(red: 0.36, green: 0.26, blue: 0.62)
    static let actionStart = Color(red: 0.36, green: 0.25, blue: 0.78)
    static let actionEnd = Color(red: 0.22, green: 0.49, blue: 0.84)
    static let secondaryText = Color(red: 0.71, green: 0.68, blue: 0.84)
    static let link = Color(red: 0.69, green: 0.62, blue: 0.99)
    static let errorTint = Color(red: 0.98, green: 0.66, blue: 0.56)
    static let errorFill = Color(red: 0.36, green: 0.14, blue: 0.16).opacity(0.55)
    static let errorStroke = Color(red: 0.86, green: 0.46, blue: 0.44).opacity(0.65)
    static let constellation = Color(red: 0.09, green: 0.25, blue: 0.50).opacity(0.65)
    static let starPurple = Color(red: 0.58, green: 0.45, blue: 0.96).opacity(0.72)
    static let starBlue = Color(red: 0.20, green: 0.46, blue: 0.70).opacity(0.68)
}
