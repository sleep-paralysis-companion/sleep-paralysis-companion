import SwiftUI
import UIKit

struct DefaultSupportSettingsView: View {
    @Bindable var model: AppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Draft
    @State private var savedDraft: Draft
    @State private var isSaving = false
    @State private var showsDiscardAlert = false
    @State private var showsSavingAlert = false
    @FocusState private var focusedContactField: ContactField?

    private enum ContactField: Hashable {
        case name, phone
    }

    private struct Draft: Equatable {
        var sleep: DefaultEpisodeSupport
        var post: DefaultEpisodeSupport
        var partnerName: String
        var partnerPhoneNumber: String

        init(settings: AppSettings?, contact: PartnerContact?) {
            sleep = settings?.defaultSleepSupport ?? .quickSleep
            post = settings?.defaultPostEpisodeSupport ?? .calmingAudio
            partnerName = contact?.name ?? ""
            partnerPhoneNumber = contact?.phoneNumber ?? ""
        }
    }

    init(model: AppModel) {
        self.model = model
        let saved = Draft(settings: model.settings, contact: model.partnerContact)
        _draft = State(initialValue: saved)
        _savedDraft = State(initialValue: saved)
    }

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
                        text: $draft.partnerName,
                        prompt: Text("Name (optional)")
                            .foregroundStyle(HomeScreenPalette.textSecondary.opacity(0.6))
                    )
                    .textContentType(.name)
                    .focused($focusedContactField, equals: .name)
                    .modifier(CosmicTextFieldModifier())

                    TextField(
                        "",
                        text: $draft.partnerPhoneNumber,
                        prompt: Text("Phone number")
                            .foregroundStyle(HomeScreenPalette.textSecondary.opacity(0.6))
                    )
                    .textContentType(.telephoneNumber)
                    .focused($focusedContactField, equals: .phone)
                    .keyboardType(.phonePad)
                    .modifier(CosmicTextFieldModifier())
                    .accessibilityIdentifier("settings.partnerPhoneNumber")

                    Text("Tactile feedback")
                        .font(AppTypographyRole.control)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.top, 8)

                    Toggle("Haptic feedback", isOn: Binding(
                        get: { model.settings?.hapticsEnabled != false },
                        set: { newValue in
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
                        $draft.sleep
                    )
                    option(
                        "waveform",
                        "Long Sleep Aid",
                        "Extended overnight support audio for deeper sleep.",
                        .longSleepAid,
                        $draft.sleep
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
                        $draft.post
                    )
                    option(
                        "music.note",
                        "Calming Audio",
                        "Play guided calming audio when you start grounding.",
                        .calmingAudio,
                        $draft.post
                    )
                    option(
                        "mic.fill",
                        "Partner Voice",
                        "Play a recorded voice message from your partner.",
                        .partnerVoice,
                        $draft.post
                    )

                    Button {
                        savePreferences()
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
            .scrollDismissesKeyboard(.interactively)
            .disabled(isSaving)
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if focusedContactField == .phone {
                    Spacer()
                    Button("Done") {
                        focusedContactField = nil
                    }
                    .accessibilityIdentifier("settings.phoneKeyboardDone")
                }
            }
            ToolbarItem(placement: .navigationBarLeading) {
                Button {
                    if allowBackNavigation() {
                        dismiss()
                    }
                } label: {
                    Image(systemName: "chevron.backward")
                }
                .accessibilityLabel("Back")
            }
        }
        .enableNativeBackGesture(shouldBegin: allowBackNavigation)
        .alert("Discard unsaved changes?", isPresented: $showsDiscardAlert) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive) {
                dismiss()
            }
        } message: {
            Text("Your last saved preferences will stay in place.")
        }
        .alert("Saving preferences…", isPresented: $showsSavingAlert) {
            Button("Keep Editing", role: .cancel) {}
        }
    }

    private func allowBackNavigation() -> Bool {
        if isSaving {
            showsSavingAlert = true
            return false
        }
        guard draft == savedDraft else {
            showsDiscardAlert = true
            return false
        }
        return true
    }

    private func savePreferences() {
        guard !isSaving else { return }
        let submitted = draft
        let hapticsEnabled = model.settings?.hapticsEnabled != false
        AppHaptics.primaryCTA(hapticsEnabled: hapticsEnabled)
        focusedContactField = nil
        isSaving = true
        Task {
            defer {
                isSaving = false
                showsSavingAlert = false
            }
            let saved = await model.savePartnerCallSettings(
                sleep: submitted.sleep,
                postEpisode: submitted.post,
                partnerName: submitted.partnerName,
                partnerPhoneNumber: submitted.partnerPhoneNumber
            )
            if saved {
                model.feedbackIsSuccess = true
                UIAccessibility.post(notification: .announcement, argument: "Preferences saved.")
                let persisted = Draft(settings: model.settings, contact: model.partnerContact)
                draft = persisted
                savedDraft = persisted
                AppHaptics.success(hapticsEnabled: hapticsEnabled)
            } else {
                AppHaptics.warning(hapticsEnabled: hapticsEnabled)
            }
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
