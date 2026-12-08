import SwiftUI

struct DefaultSupportSettingsView: View {
    @Bindable var model: AppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var sleep: DefaultEpisodeSupport = .quickSleep
    @State private var post: DefaultEpisodeSupport = .calmingAudio
    @State private var partnerName = ""
    @State private var partnerPhoneNumber = ""
    @State private var hapticsEnabled = true

    var body: some View {
        ZStack {
            HomeBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Default settings")
                        .font(AppTypographyRole.sectionTitle)

                    Text("Choose your sleep defaults and the support option you want to record after an episode.")
                        .font(AppTypographyRole.supporting)
                        .foregroundStyle(HomeScreenPalette.textSecondary)

                    Text("Support partner")
                        .font(AppTypographyRole.control)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.top, 10)

                    Text(
                        "Add one phone number to enable an explicit call from the grounding screen. " +
                            "This stays on this device."
                    )
                    .font(AppTypographyRole.supporting)
                    .foregroundStyle(HomeScreenPalette.textSecondary)

                    TextField(
                        "",
                        text: $partnerName,
                        prompt: Text("Name (optional)")
                            .foregroundStyle(HomeScreenPalette.textSecondary.opacity(0.6))
                    )
                    .textContentType(.name)
                    .modifier(CosmicTextFieldModifier())

                    TextField(
                        "",
                        text: $partnerPhoneNumber,
                        prompt: Text("Phone number")
                            .foregroundStyle(HomeScreenPalette.textSecondary.opacity(0.6))
                    )
                    .textContentType(.telephoneNumber)
                    .keyboardType(.phonePad)
                    .modifier(CosmicTextFieldModifier())
                    .accessibilityIdentifier("settings.partnerPhoneNumber")

                    Text("Tactile feedback")
                        .font(AppTypographyRole.control)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.top, 8)

                    Toggle("Haptic feedback", isOn: Binding(
                        get: { hapticsEnabled },
                        set: { newValue in
                            hapticsEnabled = newValue
                            AppHaptics.toggleChanged(isOn: newValue, hapticsEnabled: newValue)
                            model.setHapticsEnabled(newValue)
                        }
                    ))
                    .tint(HomeScreenPalette.accent)
                    .padding(14)
                    .background(HomeScreenPalette.cardSecondary, in: RoundedRectangle(cornerRadius: 16))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(HomeScreenPalette.cardBorder, lineWidth: 1)
                    }
                    .accessibilityIdentifier("settings.hapticsToggle")

                    Text("Sleep Alarm Preference")
                        .font(AppTypographyRole.control)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.top, 8)

                    option(
                        "moon.stars.fill",
                        "Quick Sleep",
                        "Short calming audio designed to help you fall asleep faster.",
                        .quickSleep,
                        $sleep
                    )
                    option(
                        "waveform",
                        "Long Sleep Aid",
                        "Extended overnight support audio for deeper sleep.",
                        .longSleepAid,
                        $sleep
                    )

                    Text("Post - Episode Support")
                        .font(AppTypographyRole.control)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.top, 8)

                    option(
                        "phone.fill",
                        "Call Partner",
                        "Make an explicit call from the grounding screen.",
                        .callPartner,
                        $post
                    )
                    option(
                        "music.note",
                        "Calming Audio",
                        "Play guided calming audio after detection.",
                        .calmingAudio,
                        $post
                    )
                    option(
                        "mic.fill",
                        "Partner Voice",
                        "Play a recorded voice message from your partner.",
                        .partnerVoice,
                        $post
                    )

                    Button {
                        AppHaptics.primaryCTA(hapticsEnabled: model.settings?.hapticsEnabled != false)
                        let saved = model.savePartnerCallSettings(
                            sleep: sleep,
                            postEpisode: post,
                            partnerName: partnerName,
                            partnerPhoneNumber: partnerPhoneNumber,
                            hapticsEnabled: hapticsEnabled
                        )
                        if saved {
                            AppHaptics.success(hapticsEnabled: model.settings?.hapticsEnabled != false)
                        } else {
                            AppHaptics.warning(hapticsEnabled: model.settings?.hapticsEnabled != false)
                        }
                    } label: {
                        Text("Save Preferences")
                            .font(AppTypographyRole.control)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(
                                LinearGradient(
                                    colors: [HomeScreenPalette.accent, HomeScreenPalette.iconTint],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ),
                                in: RoundedRectangle(cornerRadius: 18)
                            )
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 12)
                }
                .padding(AppAccessibility.contentPadding(for: dynamicTypeSize))
                .padding(.bottom, 24)
                .frame(maxWidth: 680, alignment: .leading)
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .onAppear {
            sleep = model.settings?.defaultSleepSupport ?? .quickSleep
            post = model.settings?.defaultPostEpisodeSupport ?? .calmingAudio
            partnerName = model.partnerContact?.name ?? ""
            partnerPhoneNumber = model.partnerContact?.phoneNumber ?? ""
            hapticsEnabled = model.settings?.hapticsEnabled ?? true
        }
    }

    private func option(
        _ symbolName: String,
        _ title: String,
        _ subtitle: String,
        _ value: DefaultEpisodeSupport,
        _ selection: Binding<DefaultEpisodeSupport>
    ) -> some View {
        let isSelected = selection.wrappedValue == value
        return Button {
            AppHaptics.selectionChanged(hapticsEnabled: model.settings?.hapticsEnabled != false)
            selection.wrappedValue = value
        } label: {
            HStack(spacing: 14) {
                Image(systemName: symbolName)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(HomeScreenPalette.iconTint)
                    .frame(width: 44, height: 44)
                    .background(HomeScreenPalette.iconBackground, in: RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(HomeScreenPalette.blueBorder, lineWidth: 1)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(AppTypographyRole.control)
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(AppTypographyRole.caption)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                }

                Spacer()

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? HomeScreenPalette.accent : HomeScreenPalette.textSecondary
                        .opacity(0.6))
                    .font(.title3)
            }
            .padding(14)
            .background(
                isSelected ? HomeScreenPalette.card : HomeScreenPalette.cardSecondary,
                in: RoundedRectangle(cornerRadius: 18)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(
                        isSelected ? HomeScreenPalette.accent : HomeScreenPalette.cardBorder,
                        lineWidth: isSelected ? 1.5 : 1
                    )
            }
        }
        .buttonStyle(.plain)
    }
}
