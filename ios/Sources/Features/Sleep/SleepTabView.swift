import SwiftUI

struct SleepTabView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var model: AppModel
    @State private var mode: ScheduleUIKind = .sleep
    @State private var draft: ScheduleUIModel = .newSleep
    @State private var lastSyncedSchedule: ScheduleUIModel?
    @State private var isInitialized = false
    @State private var isSaveConfirmed = false
    @State private var resetConfirmationTask: Task<Void, Never>?

    init(model: AppModel, initialDraft: ScheduleUIModel? = nil) {
        self.model = model
        var latest = model.tonightScheduleUIModel
        if latest.isWakeOnly {
            latest.updateWakeOnlyNextOccurrence()
        }

        let initial: ScheduleUIModel
        let synced: ScheduleUIModel
        if let initialDraft {
            var normalized = initialDraft
            if normalized.isWakeOnly {
                normalized.updateWakeOnlyNextOccurrence()
            }
            initial = normalized
            synced = normalized
        } else if var savedDraft = model.sleepTabDraft,
                  let savedLastSynced = model.sleepTabLastSyncedSchedule,
                  savedDraft.id == latest.id,
                  savedLastSynced.id == latest.id,
                  Self.schedulesMatchIgnoringEnabled(savedLastSynced, latest)
        {
            savedDraft.isEnabled = latest.isEnabled
            var updatedSynced = savedLastSynced
            updatedSynced.isEnabled = latest.isEnabled
            initial = savedDraft
            synced = updatedSynced
        } else {
            initial = latest
            synced = latest
            model.sleepTabDraft = nil
            model.sleepTabLastSyncedSchedule = nil
        }

        _draft = State(initialValue: initial)
        _lastSyncedSchedule = State(initialValue: synced)
        _mode = State(initialValue: initial.kind == .wakeOnly ? .wakeOnly : .sleep)
        _isInitialized = State(initialValue: true)
    }

    var body: some View {
        ZStack {
            NightBackground()

            VStack(spacing: 0) {
                header
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 10)

                ScheduleModeSelector(selection: $mode, prefix: "sleep")
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)

                TabView(selection: $mode) {
                    ScrollView {
                        alarmContent(for: .sleep)
                            .padding(.horizontal, 20)
                            .padding(.top, 4)
                            .padding(.bottom, 20)
                    }
                    .scrollIndicators(.hidden)
                    .tag(ScheduleUIKind.sleep)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("sleep.fullAlarmPage")

                    ScrollView {
                        alarmContent(for: .wakeOnly)
                            .padding(.horizontal, 20)
                            .padding(.top, 4)
                            .padding(.bottom, 20)
                    }
                    .scrollIndicators(.hidden)
                    .tag(ScheduleUIKind.wakeOnly)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("sleep.wakeOnlyPage")
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .simultaneousGesture(
                    DragGesture().onChanged { _ in
                        AppHaptics.preparePageSnap()
                    }
                )
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                saveAlarmFloatingBar
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .toolbar(.hidden, for: .navigationBar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sleep.tab")
        .onAppear {
            syncDraftFromModelIfClean(forceInitialize: !isInitialized)
        }
        .onChange(of: model.alarmSchedules) { _, _ in
            syncDraftFromModelIfClean(forceInitialize: false)
        }
        .onChange(of: mode) { _, newMode in
            AppHaptics.pageSnap(hapticsEnabled: model.settings?.hapticsEnabled != false)
            if newMode == .sleep {
                draft.kind = .sleep
                if draft.repeatWeekdaysMask == 0 {
                    draft.repeatWeekdaysMask = 0b0111_1111
                }
                draft.oneTimeDate = nil
                if draft.bedtimeHour == 0, draft.bedtimeMinute == 0 {
                    draft.bedtimeHour = model.sleepSchedule.sleepHour
                    draft.bedtimeMinute = model.sleepSchedule.sleepMinute
                }
            } else {
                draft.kind = .wakeOnly
                draft.repeatWeekdaysMask = 0
                draft.updateWakeOnlyNextOccurrence()
            }
        }
        .onChange(of: draft) { _, newDraft in
            if newDraft == lastSyncedSchedule {
                model.sleepTabDraft = nil
                model.sleepTabLastSyncedSchedule = nil
            } else {
                model.sleepTabDraft = newDraft
                model.sleepTabLastSyncedSchedule = lastSyncedSchedule
            }
        }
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
        .onChange(of: model.tonightScheduleID) { _, _ in
            let latest = model.tonightScheduleUIModel
            if draft.id == latest.id {
                draft.isEnabled = latest.isEnabled
            } else {
                draft = latest
                if draft.isWakeOnly {
                    draft.updateWakeOnlyNextOccurrence()
                }
                mode = draft.kind == .wakeOnly ? .wakeOnly : .sleep
            }
        }
        .onChange(of: model.tonightScheduleUIModel.isEnabled) { _, newValue in
            if draft.isEnabled != newValue {
                draft.isEnabled = newValue
            }
        }
        .onChange(of: model.tonightScheduleSaveState) { _, newState in
            switch newState {
            case let .savedLocally(scheduleID, _) where scheduleID == draft.id:
                AppHaptics.success(hapticsEnabled: model.settings?.hapticsEnabled != false)
                withAnimation(.easeInOut(duration: 0.2)) {
                    isSaveConfirmed = true
                }
                resetConfirmationTask?.cancel()
                resetConfirmationTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isSaveConfirmed = false
                    }
                }
            case let .failedLocally(scheduleID, _) where scheduleID == draft.id:
                AppHaptics.warning(hapticsEnabled: model.settings?.hapticsEnabled != false)
                resetConfirmationTask?.cancel()
                withAnimation(.easeInOut(duration: 0.2)) {
                    isSaveConfirmed = false
                }
            default:
                break
            }
        }
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 10) {
                headerTitleBlock
                alarmToggleButton
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    headerTitleBlock
                    Spacer(minLength: 8)
                    alarmToggleButton
                }

                VStack(alignment: .leading, spacing: 10) {
                    headerTitleBlock
                    alarmToggleButton
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var headerTitleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Tonight's Alarm")
                .font(AppFont.inter(size: 11, relativeTo: .caption, weight: .bold))
                .tracking(1.2)
                .foregroundStyle(
                    draft.isEnabled
                        ? Color(red: 0.72, green: 0.58, blue: 1).opacity(0.85)
                        : Color(red: 0.72, green: 0.71, blue: 0.82).opacity(0.85)
                )
                .textCase(.uppercase)

            Text("Sleep Setup")
                .font(AppFont.latoBold(size: 26, relativeTo: .title))
                .foregroundStyle(Color.white)
        }
    }

    private var alarmToggleButton: some View {
        AlarmEnabledToggle(
            isEnabled: draft.isEnabled,
            accessibilityIdentifier: "sleep.alarmToggle",
            action: toggleAlarm
        )
    }

    private func alarmContent(for kind: ScheduleUIKind) -> some View {
        VStack(spacing: 14) {
            ScheduleAlarmFields(
                draft: $draft,
                kind: kind,
                prefix: "sleep",
                hapticsEnabled: model.settings?.hapticsEnabled != false
            ) {
                HStack {
                    Text(kind == .wakeOnly ? "Alarm Sound" : "Wake Sound")
                        .font(AppFont.inter(size: 13, relativeTo: .subheadline, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.85))
                    Spacer()
                    Menu {
                        ForEach(model.scheduleAudioOptions) { option in
                            Button(option.title) {
                                draft.wakeAudio = option
                            }
                        }
                    } label: {
                        Text("\(draft.wakeAudio.title) ›")
                            .font(AppFont.inter(size: 13, relativeTo: .subheadline, weight: .medium))
                            .foregroundStyle(Color(red: 0.72, green: 0.58, blue: 1))
                            .padding(.vertical, 10)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("sleep.soundSelector")
                }
            }

            if kind == .wakeOnly {
                Text("Swipe right to return to Full Alarm")
                    .font(AppFont.inter(size: 12, relativeTo: .footnote))
                    .foregroundStyle(Color.white.opacity(0.45))
                    .padding(.top, 4)
            }

            // Manage all schedules link
            Button {
                model.open(.alarmHistory)
            } label: {
                Text("Manage all schedules in History ›")
                    .font(AppFont.inter(size: 13, relativeTo: .footnote, weight: .medium))
                    .foregroundStyle(Color(red: 0.72, green: 0.58, blue: 1).opacity(0.9))
                    .underline()
                    .frame(maxWidth: .infinity, alignment: .center)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Manage sleep schedules")
            .accessibilityIdentifier("home.editSchedule")
        }
    }

    var currentDraft: ScheduleUIModel {
        draft
    }

    mutating func setWakeUpWindowForTesting(_ minutes: Int) {
        var updated = draft
        updated.gentleWakeLeadMinutes = minutes
        _draft = State(initialValue: updated)
    }

    // MARK: - Floating Save Alarm Bar

    private var saveAlarmFloatingBar: some View {
        VStack(spacing: 0) {
            Button {
                saveAlarm()
            } label: {
                HStack(spacing: 8) {
                    if isSaveConfirmed {
                        Image(systemName: "checkmark")
                            .font(.system(size: 16, weight: .bold))
                        Text("Saved ✓")
                            .font(AppFont.inter(size: 16, relativeTo: .headline, weight: .semibold))
                    } else {
                        Image(systemName: "bell.badge.fill")
                            .font(.system(size: 16, weight: .semibold))
                        Text("Save Alarm")
                            .font(AppFont.inter(size: 16, relativeTo: .headline, weight: .semibold))
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 52)
                .background {
                    if isSaveConfirmed {
                        Color(red: 0.20, green: 0.70, blue: 0.40)
                    } else {
                        LinearGradient(
                            colors: [
                                Color(red: 0.40, green: 0.28, blue: 0.83),
                                Color(red: 0.20, green: 0.49, blue: 0.84),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    }
                }
                .foregroundStyle(.white)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(
                    color: (isSaveConfirmed
                        ? Color(red: 0.20, green: 0.70, blue: 0.40)
                        : Color(red: 0.40, green: 0.28, blue: 0.83)).opacity(0.40),
                    radius: 12,
                    y: 4
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sleep.saveAlarmButton")
            .accessibilityLabel(isSaveConfirmed ? "Saved ✓" : "Save Alarm")
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 16)
        }
        .background {
            LinearGradient(
                colors: [
                    Color(red: 0.04, green: 0.03, blue: 0.14).opacity(0),
                    Color(red: 0.04, green: 0.03, blue: 0.14).opacity(0.8),
                    Color(red: 0.04, green: 0.03, blue: 0.14),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        }
    }

    private func syncDraftFromModelIfClean(forceInitialize: Bool) {
        var latest = model.tonightScheduleUIModel
        if latest.isWakeOnly {
            latest.updateWakeOnlyNextOccurrence()
        }

        if forceInitialize {
            draft = latest
            lastSyncedSchedule = latest
            mode = latest.kind == .wakeOnly ? .wakeOnly : .sleep
            isInitialized = true
            return
        }

        if draft == lastSyncedSchedule || draft.id != latest.id {
            draft = latest
            lastSyncedSchedule = latest
            mode = latest.kind == .wakeOnly ? .wakeOnly : .sleep
            model.sleepTabDraft = nil
            model.sleepTabLastSyncedSchedule = nil
        } else if draft.isEnabled != latest.isEnabled {
            draft.isEnabled = latest.isEnabled
            lastSyncedSchedule?.isEnabled = latest.isEnabled
            model.sleepTabDraft = draft
            model.sleepTabLastSyncedSchedule = lastSyncedSchedule
        }
    }

    private static func schedulesMatchIgnoringEnabled(
        _ lhs: ScheduleUIModel,
        _ rhs: ScheduleUIModel
    ) -> Bool {
        var normalizedLHS = lhs
        var normalizedRHS = rhs
        normalizedLHS.isEnabled = false
        normalizedRHS.isEnabled = false
        return normalizedLHS == normalizedRHS
    }

    func toggleAlarm() {
        let newValue = !model.tonightScheduleUIModel.isEnabled
        AppHaptics.toggleChanged(
            isOn: newValue,
            hapticsEnabled: model.settings?.hapticsEnabled != false
        )
        draft.isEnabled = newValue
        model.toggleTonightSchedule(enabled: newValue)
    }

    func saveAlarm() {
        var updatedDraft = draft
        if updatedDraft.isWakeOnly {
            updatedDraft.updateWakeOnlyNextOccurrence()
        }
        draft = updatedDraft
        lastSyncedSchedule = updatedDraft
        model.sleepTabDraft = nil
        model.sleepTabLastSyncedSchedule = nil
        AppHaptics.primaryCTA(hapticsEnabled: model.settings?.hapticsEnabled != false)
        let accepted = model.saveTonightScheduleDraft(updatedDraft, immediate: true, autoStartUnwind: true)
        guard accepted else {
            AppHaptics.warning(hapticsEnabled: model.settings?.hapticsEnabled != false)
            withAnimation(.easeInOut(duration: 0.2)) {
                isSaveConfirmed = false
            }
            return
        }
    }
}
