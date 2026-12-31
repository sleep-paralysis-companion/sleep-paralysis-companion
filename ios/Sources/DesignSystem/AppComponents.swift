import SwiftUI

struct AppPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(AppTypographyRole.control)
            .multilineTextAlignment(.center)
            .foregroundStyle(Color.white)
            .padding(.horizontal, AppSpacing.standard)
            .frame(maxWidth: .infinity, minHeight: AppSpacing.minimumControl)
            .background(isEnabled ? AppColorRole.accent : Color.secondary)
            .clipShape(RoundedRectangle(cornerRadius: AppShape.controlRadius))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct AppSecondaryButtonStyle: ButtonStyle {
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(AppTypographyRole.control)
            .multilineTextAlignment(.center)
            .foregroundStyle(AppColorRole.accent)
            .padding(.horizontal, AppSpacing.standard)
            .frame(maxWidth: .infinity, minHeight: AppSpacing.minimumControl)
            .background(AppColorRole.surface)
            .clipShape(RoundedRectangle(cornerRadius: AppShape.controlRadius))
            .overlay {
                RoundedRectangle(cornerRadius: AppShape.controlRadius)
                    .stroke(
                        AppColorRole.separator(contrast),
                        lineWidth: contrast == .increased ? 2 : 1
                    )
            }
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

struct AppCard<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(AppSpacing.standard)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(reduceTransparency ? AppColorRole.surface : AppColorRole.elevatedSurface)
            .clipShape(RoundedRectangle(cornerRadius: AppShape.cardRadius))
            .overlay {
                RoundedRectangle(cornerRadius: AppShape.cardRadius)
                    .stroke(
                        AppColorRole.separator(contrast),
                        lineWidth: contrast == .increased ? 2 : 1
                    )
            }
    }
}

struct AppFeedbackBanner: View {
    let message: String
    var isSuccess = false

    var body: some View {
        HStack(alignment: .top, spacing: AppSpacing.compact) {
            Image(systemName: isSuccess ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(isSuccess ? Color.green : AppColorRole.error)
                .accessibilityHidden(true)
            Text(message)
                .font(AppTypographyRole.body)
                .foregroundStyle(AppColorRole.textPrimary)
        }
        .padding(AppSpacing.standard)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppColorRole.surface)
        .clipShape(RoundedRectangle(cornerRadius: AppShape.controlRadius))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isSuccess ? Text("Success") : Text("feedback.accessibility.label"))
        .accessibilityValue(message)
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("feedback.banner")
    }
}

struct AppDismissibleFeedbackBanner: View {
    let message: String
    var isSuccess = false
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: AppSpacing.compact) {
            AppFeedbackBanner(message: message, isSuccess: isSuccess)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.white.opacity(0.82))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss message")
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }
}

struct AppStateView: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let systemImage: String
    let actionTitle: LocalizedStringKey?
    let action: (() -> Void)?
    var isBusy: Bool = false
    var headingAccessibilityIdentifier: String?
    var actionAccessibilityIdentifier: String?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppAccessibility.verticalSpacing(for: dynamicTypeSize)) {
                Image(systemName: systemImage)
                    .font(.largeTitle)
                    .foregroundStyle(AppColorRole.accent)
                    .accessibilityHidden(true)
                Text(title)
                    .font(AppTypographyRole.screenTitle)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                    .accessibilityIdentifier(headingAccessibilityIdentifier ?? "")
                Text(message)
                    .font(AppTypographyRole.body)
                    .foregroundStyle(AppColorRole.textSecondary)
                if isBusy {
                    ProgressView()
                        .tint(AppColorRole.accent)
                        .accessibilityLabel("Finishing local deletion")
                        .accessibilityIdentifier("recoverableError.busy")
                }
                if let actionTitle, let action {
                    Button(action: action) {
                        Text(actionTitle)
                    }
                    .buttonStyle(AppPrimaryButtonStyle())
                    .disabled(isBusy)
                    .accessibilityIdentifier(actionAccessibilityIdentifier ?? "")
                }
            }
            .padding(AppAccessibility.contentPadding(for: dynamicTypeSize))
            .frame(maxWidth: 680, alignment: .leading)
        }
        .background(AppColorRole.background)
        .task {
            titleFocused = true
        }
    }
}

struct AppFeatureCard: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let systemImage: String
    let actionTitle: LocalizedStringKey
    let accessibilityIdentifier: String
    let action: () -> Void

    var body: some View {
        AppCard {
            VStack(alignment: .leading, spacing: AppSpacing.compact) {
                Label {
                    Text(title)
                        .font(AppTypographyRole.cardTitle)
                } icon: {
                    Image(systemName: systemImage)
                        .foregroundStyle(AppColorRole.accent)
                }
                Text(detail)
                    .font(AppTypographyRole.body)
                    .foregroundStyle(AppColorRole.textSecondary)
                Button(action: action) {
                    Text(actionTitle)
                }
                .buttonStyle(AppSecondaryButtonStyle())
                .accessibilityIdentifier(accessibilityIdentifier)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

struct AlarmEnabledToggle: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isEnabled: Bool
    let accessibilityIdentifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: isEnabled ? "bell.fill" : "bell.slash.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(foregroundColor)
                    .accessibilityHidden(true)

                Text(isEnabled ? "Alarm On" : "Alarm Off")
                    .font(AppFont.interSemiBold(size: 16, relativeTo: .headline))
                    .foregroundStyle(foregroundColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                switchTrack
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 50)
            .background {
                Capsule(style: .continuous)
                    .fill(containerBackground)
            }
            .overlay {
                Capsule(style: .continuous)
                    .stroke(borderColor, lineWidth: 1.25)
            }
            .shadow(
                color: isEnabled
                    ? Color(red: 0.49, green: 0.28, blue: 0.96).opacity(0.38)
                    : Color.black.opacity(0.22),
                radius: isEnabled ? 10 : 4,
                y: 2
            )
            .contentShape(Capsule(style: .continuous))
            .animation(
                reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.82),
                value: isEnabled
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityIdentifier)
        .accessibilityLabel("Tonight's alarm")
        .accessibilityValue(isEnabled ? "On" : "Off")
        .accessibilityHint("Toggles tonight's alarm on or off")
    }

    private var switchTrack: some View {
        ZStack(alignment: isEnabled ? .trailing : .leading) {
            Capsule(style: .continuous)
                .fill(
                    isEnabled
                        ? Color(red: 0.22, green: 0.10, blue: 0.48).opacity(0.55)
                        : Color.white.opacity(0.16)
                )
                .frame(width: 36, height: 22)
                .overlay {
                    Capsule(style: .continuous)
                        .stroke(
                            isEnabled
                                ? Color.white.opacity(0.32)
                                : Color.white.opacity(0.28),
                            lineWidth: 1
                        )
                }

            Circle()
                .fill(isEnabled ? Color.white : Color.white.opacity(0.88))
                .frame(width: 16, height: 16)
                .padding(.horizontal, 3)
                .shadow(color: Color.black.opacity(0.25), radius: 2, y: 1)
        }
        .accessibilityHidden(true)
    }

    private var foregroundColor: Color {
        isEnabled ? .white : Color.white.opacity(0.92)
    }

    private var containerBackground: LinearGradient {
        if isEnabled {
            LinearGradient(
                colors: [
                    Color(red: 0.56, green: 0.34, blue: 0.98),
                    Color(red: 0.44, green: 0.23, blue: 0.90),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            LinearGradient(
                colors: [
                    Color(red: 0.16, green: 0.15, blue: 0.31),
                    Color(red: 0.12, green: 0.12, blue: 0.24),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private var borderColor: Color {
        isEnabled
            ? Color(red: 0.80, green: 0.69, blue: 1.0).opacity(0.85)
            : Color(red: 0.42, green: 0.40, blue: 0.64).opacity(0.85)
    }
}
