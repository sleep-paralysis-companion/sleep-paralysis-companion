import SwiftUI

/// Create/edit surface for both recurring sleep schedules and one-time
/// wake-only alarms. The engine supplies audio choices and receives the
/// complete draft when the user taps Save.
struct AlarmScheduleEditorView: View {
    let originalSchedule: ScheduleUIModel?
    let audioOptions: [ScheduleUIAudioSelection]
    let hapticsEnabled: Bool
    let onCancel: () -> Void
    let onSave: (ScheduleUIModel) -> Void
    let onDelete: ((ScheduleUIModel) -> Void)?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var nameIsFocused: Bool
    @State private var draft: ScheduleUIModel
    @State private var isDeleteConfirmationPresented = false
    @State private var isAudioExpanded = false
    @State private var selectedNotificationAssetID: String
    @State private var changedNotificationSound = false

    init(
        schedule: ScheduleUIModel? = nil,
        audioOptions: [ScheduleUIAudioSelection] = [],
        hapticsEnabled: Bool = true,
        onCancel: @escaping () -> Void = {},
        onSave: @escaping (ScheduleUIModel) -> Void = { _ in },
        onDelete: ((ScheduleUIModel) -> Void)? = nil
    ) {
        originalSchedule = schedule
        self.audioOptions = audioOptions
        self.hapticsEnabled = hapticsEnabled
        self.onCancel = onCancel
        self.onSave = onSave
        self.onDelete = onDelete
        var initialDraft = schedule ?? .newSleep
        if schedule == nil {
            initialDraft.name = ""
        }
        if initialDraft.isWakeOnly {
            initialDraft.updateWakeOnlyNextOccurrence()
        }
        _draft = State(initialValue: initialDraft)
        _selectedNotificationAssetID = State(
            initialValue: AlarmSoundSelectionStore.selectedNotificationAssetID()
                ?? SystemAudioAssets.defaultNotificationAssetID
        )
    }

    var body: some View {
        ZStack {
            NightBackground()

            VStack(spacing: 12) {
                header
                    .padding(.horizontal, 20)
                    .padding(.top, 12)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        scheduleSwitch
                        ScheduleModeSelector(selection: kindBinding, prefix: "schedule.editor")
                        ScheduleAlarmFields(
                            draft: $draft,
                            kind: draft.kind,
                            prefix: "schedule.editor",
                            hapticsEnabled: hapticsEnabled
                        ) {
                            audioSection
                        }
                        optionsCard
                        saveButton

                        if originalSchedule != nil, onDelete != nil {
                            deleteButton
                        }
                    }
                    .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 18 : 20)
                    .padding(.bottom, 34)
                    .frame(maxWidth: 600, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .scrollIndicators(.hidden)
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("schedule.editor")
        .onChange(of: draft.wakeHour) { _, _ in
            if draft.isWakeOnly {
                draft.updateWakeOnlyNextOccurrence()
            }
        }
        .onChange(of: draft.wakeMinute) { _, _ in
            if draft.isWakeOnly {
                draft.updateWakeOnlyNextOccurrence()
            }
        }
        .alert("Delete schedule?", isPresented: $isDeleteConfirmationPresented) {
            Button("Delete", role: .destructive) {
                delete()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This schedule will be removed from your alarm list.")
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Button(action: cancel) {
                Image(systemName: "arrow.left")
                    .font(.system(size: 20, weight: .medium))
                    .frame(width: 44, height: 44)
                    .background(Color.white.opacity(0.07))
                    .clipShape(Circle())
                    .overlay {
                        Circle()
                            .stroke(Color.white.opacity(0.14), lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")
            .accessibilityIdentifier("schedule.editor.back")

            Text(originalSchedule == nil ? "New schedule" : "Edit schedule")
                .font(AppFont.latoBold(size: dynamicTypeSize.isAccessibilitySize ? 24 : 26, relativeTo: .title))
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 8)

            Button("Save", action: save)
                .font(AppFont.inter(size: 16, relativeTo: .headline, weight: .semibold))
                .foregroundStyle(draft.isValid ? Color(red: 0.72, green: 0.60, blue: 1) : Color.white.opacity(0.35))
                .frame(minWidth: 44, minHeight: 44)
                .disabled(!draft.isValid)
                .accessibilityIdentifier("schedule.editor.headerSave")
        }
    }

    private var scheduleSwitch: some View {
        let toggle = AlarmEnabledToggle(
            isEnabled: draft.isEnabled,
            accessibilityIdentifier: "schedule.editor.enabled"
        ) {
            draft.isEnabled.toggle()
            AppHaptics.toggleChanged(isOn: draft.isEnabled, hapticsEnabled: hapticsEnabled)
        }
        .accessibilityLabel("Enable schedule")
        .accessibilityHint("Applies when you save this schedule.")

        let label = Text("Turn on after saving")
            .font(AppTypographyRole.control)
            .foregroundStyle(Color.white.opacity(0.85))

        return ViewThatFits(in: .horizontal) {
            HStack {
                label
                Spacer(minLength: 8)
                toggle
            }
            VStack(alignment: .leading, spacing: 6) {
                label
                toggle
            }
        }
    }

    // MARK: - Options Card

    private var optionsCard: some View {
        ScheduleEditorCard {
            VStack(alignment: .leading, spacing: 16) {
                // Name Field
                VStack(alignment: .leading, spacing: 6) {
                    Text("Schedule name (optional)")
                        .font(AppTypographyRole.label)
                        .foregroundStyle(Color.white.opacity(0.58))
                    TextField("e.g. Work nights", text: $draft.name)
                        .font(AppFont.inter(size: 16, relativeTo: .body))
                        .focused($nameIsFocused)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityIdentifier("schedule.editor.name")
                }

                if !draft.isWakeOnly {
                    Divider().overlay(Color.white.opacity(0.10))
                    bedtimeNotificationSoundMenu
                }
            }
        }
    }

    // MARK: - Audio Section

    private var audioSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.22)) {
                    isAudioExpanded.toggle()
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "music.note")
                        .foregroundStyle(Color(red: 0.72, green: 0.57, blue: 1))
                        .frame(width: 26)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Wake-up sound")
                            .font(AppTypographyRole.control)
                        Text(draft.wakeAudio.title)
                            .font(AppTypographyRole.footnote)
                            .foregroundStyle(Color.white.opacity(0.65))
                    }

                    Spacer(minLength: 8)

                    Image(systemName: isAudioExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.45))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Wake-up sound: \(draft.wakeAudio.title)")
            .accessibilityIdentifier("schedule.editor.audio")

            if isAudioExpanded {
                VStack(spacing: 0) {
                    ForEach(audioChoices) { option in
                        AudioChoiceRow(
                            option: option,
                            isSelected: option.id == draft.wakeAudio.id,
                            action: {
                                draft.wakeAudio = option
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    isAudioExpanded = false
                                }
                            }
                        )
                        if option.id != audioChoices.last?.id {
                            Divider().overlay(Color.white.opacity(0.10))
                        }
                    }
                }
                .padding(.top, 4)
            }

            if !draft.wakeAudio.isAvailable {
                Label("Audio unavailable on this device", systemImage: "exclamationmark.triangle.fill")
                    .font(AppTypographyRole.footnote)
                    .foregroundStyle(Color.orange.opacity(0.92))
                    .padding(.top, 2)
                    .accessibilityIdentifier("schedule.editor.audioUnavailable")
            }
        }
    }

    // MARK: - Save and Delete Buttons

    private var saveButton: some View {
        Button(action: save) {
            Label(originalSchedule == nil ? "Create schedule" : "Save changes", systemImage: "checkmark")
        }
        .buttonStyle(AppPrimaryButtonStyle())
        .disabled(!draft.isValid)
        .accessibilityIdentifier("schedule.editor.save")
    }

    private var deleteButton: some View {
        Button(role: .destructive) {
            isDeleteConfirmationPresented = true
        } label: {
            Label("Delete schedule", systemImage: "trash")
                .frame(maxWidth: .infinity, minHeight: 48)
        }
        .font(AppTypographyRole.control)
        .foregroundStyle(Color.red.opacity(0.9))
        .accessibilityIdentifier("schedule.editor.delete")
    }

    // MARK: - Helpers

    private var bedtimeNotificationSoundMenu: some View {
        Menu {
            Button("Gentle chime (SPCNotification)") {
                selectedNotificationAssetID = SystemAudioAssets.defaultNotificationAssetID
                changedNotificationSound = true
            }

            Button("System default sound") {
                selectedNotificationAssetID = "system-default"
                changedNotificationSound = true
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "bell.fill")
                    .foregroundStyle(Color(red: 0.72, green: 0.57, blue: 1))
                    .frame(width: 26)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Reminder sound")
                        .font(AppTypographyRole.control)

                    Text(notificationSoundTitle)
                        .font(AppTypographyRole.footnote)
                        .foregroundStyle(Color.white.opacity(0.55))
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.45))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Reminder sound")
        .accessibilityValue(notificationSoundTitle)
        .accessibilityIdentifier("schedule.editor.notificationSound")
    }

    private var notificationSoundTitle: String {
        selectedNotificationAssetID == "system-default"
            ? "System default sound"
            : "Gentle chime (SPCNotification)"
    }

    private var kindBinding: Binding<ScheduleUIKind> {
        Binding(
            get: { draft.kind },
            set: { kind in
                draft.kind = kind
                if kind == .wakeOnly {
                    draft.updateWakeOnlyNextOccurrence()
                    draft.repeatWeekdaysMask = 0
                } else {
                    draft.oneTimeDate = nil
                    if draft.repeatWeekdaysMask == 0 {
                        draft.repeatWeekdaysMask = 0b0111_1111
                    }
                }
            }
        )
    }

    private var audioChoices: [ScheduleUIAudioSelection] {
        let baseChoices = audioOptions.isEmpty
            ? [.bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise")]
            : audioOptions

        var combined: [ScheduleUIAudioSelection] = []
        combined.append(normalizeAudioSelection(draft.wakeAudio))
        combined.append(contentsOf: baseChoices.map(normalizeAudioSelection))

        var seenIDs = Set<String>()
        var seenTitles = Set<String>()
        var deduplicated: [ScheduleUIAudioSelection] = []

        for choice in combined {
            let normalizedTitle = choice.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !seenIDs.contains(choice.id), !seenTitles.contains(normalizedTitle) {
                seenIDs.insert(choice.id)
                seenTitles.insert(normalizedTitle)
                deduplicated.append(choice)
            }
        }
        return deduplicated
    }

    private func normalizeAudioSelection(_ selection: ScheduleUIAudioSelection) -> ScheduleUIAudioSelection {
        switch selection {
        case let .bundled(id, _):
            if id == SystemAudioAssets.defaultAlarmAssetID || id == SystemAudioAssets.defaultAlarmFileName {
                return .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise")
            }
            return selection
        default:
            return selection
        }
    }

    func cancel() {
        AppHaptics.secondaryCTA(hapticsEnabled: hapticsEnabled)
        onCancel()
    }

    func delete() {
        guard let onDelete else { return }
        AppHaptics.warning(hapticsEnabled: hapticsEnabled)
        onDelete(draft)
    }

    func save() {
        if draft.isWakeOnly {
            draft.updateWakeOnlyNextOccurrence()
        }
        guard draft.isValid else {
            AppHaptics.warning(hapticsEnabled: hapticsEnabled)
            nameIsFocused = true
            return
        }
        AppHaptics.primaryCTA(hapticsEnabled: hapticsEnabled)
        if changedNotificationSound, !draft.isWakeOnly {
            AlarmSoundSelectionStore.selectNotification(
                assetID: selectedNotificationAssetID,
                fileName: selectedNotificationAssetID == "system-default"
                    ? "default"
                    : SystemAudioAssets.defaultNotificationFileName
            )
        }
        onSave(draft)
    }
}
