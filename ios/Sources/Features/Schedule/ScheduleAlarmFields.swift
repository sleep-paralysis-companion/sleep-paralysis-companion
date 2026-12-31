import SwiftUI

/// Both editors render the same modes. Only their parents decide when drafts are saved.
struct ScheduleModeSelector: View {
    @Binding var selection: ScheduleUIKind
    let prefix: String

    var body: some View {
        HStack(spacing: 0) {
            segment(.sleep, title: "Full Alarm (Bed + Wake)", identifier: "full")
            segment(.wakeOnly, title: "Wake Only", identifier: "wakeOnly")
        }
        .padding(3)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(prefix).kind")
    }

    private func segment(_ kind: ScheduleUIKind, title: String, identifier: String) -> some View {
        Button {
            AppHaptics.preparePageSnap()
            withAnimation(.easeInOut(duration: 0.22)) {
                selection = kind
            }
        } label: {
            Text(title)
                .font(AppFont.inter(size: 12, relativeTo: .caption, weight: .semibold))
                .foregroundStyle(selection == kind ? Color.white : Color.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background {
                    if selection == kind {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(red: 0.45, green: 0.25, blue: 0.90))
                            .shadow(color: Color(red: 0.45, green: 0.25, blue: 0.90).opacity(0.45), radius: 5, y: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == kind ? .isSelected : [])
        .accessibilityIdentifier("\(prefix).segment.\(identifier)")
    }
}

struct ScheduleAlarmFields<SoundSelection: View>: View {
    @Binding var draft: ScheduleUIModel
    let kind: ScheduleUIKind
    let prefix: String
    let hapticsEnabled: Bool
    @ViewBuilder let soundSelection: SoundSelection

    private var wakeOnly: Bool {
        kind == .wakeOnly
    }

    var body: some View {
        VStack(spacing: 14) {
            if !wakeOnly {
                bedtimeCard
            }

            wakeCard

            if !wakeOnly {
                ScheduleEditorCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Repeat Days")
                            .font(AppFont.inter(size: 13, relativeTo: .subheadline, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.85))
                        WeekdaySelector(mask: $draft.repeatWeekdaysMask)
                        if draft.repeatWeekdaysMask == 0 {
                            Text("Choose at least one day.")
                                .font(AppTypographyRole.footnote)
                                .foregroundStyle(Color.orange)
                        }
                        divider
                        soundSelection
                    }
                }
            }
        }
    }

    private var bedtimeCard: some View {
        ScheduleEditorCard {
            VStack(alignment: .leading, spacing: 10) {
                timeHeader(
                    title: "BEDTIME",
                    symbol: "moon.fill",
                    time: formatTime(hour: draft.bedtimeHour, minute: draft.bedtimeMinute),
                    color: Color(red: 0.82, green: 0.74, blue: 1)
                )
                ScheduleTimeWheelPicker(hour: $draft.bedtimeHour, minute: $draft.bedtimeMinute)
                    .accessibilityIdentifier("\(prefix).bedtimeWheel")
                divider
                HStack {
                    Text("Bedtime reminder")
                        .font(AppFont.inter(size: 13, relativeTo: .footnote))
                        .foregroundStyle(Color.white.opacity(0.65))
                    Spacer()
                    Menu {
                        Button("Off") { draft.bedtimeReminderLeadMinutes = nil }
                        Button("At bedtime") { draft.bedtimeReminderLeadMinutes = 0 }
                        ForEach([5, 10, 15, 30, 60], id: \.self) { minutes in
                            Button("\(minutes) min before") {
                                draft.bedtimeReminderLeadMinutes = minutes
                            }
                        }
                    } label: {
                        Text(reminderLabel)
                            .font(AppFont.inter(size: 13, relativeTo: .footnote, weight: .medium))
                            .foregroundStyle(Color(red: 0.72, green: 0.58, blue: 1))
                            .padding(.horizontal, 8)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Bedtime reminder")
                    .accessibilityValue(reminderLabel)
                    .accessibilityIdentifier("\(prefix).bedtimeReminder")
                }
            }
        }
    }

    private var reminderLabel: String {
        guard let minutes = draft.bedtimeReminderLeadMinutes else { return "Off" }
        return minutes == 0 ? "At bedtime" : "\(minutes) min before"
    }

    private var wakeCard: some View {
        ScheduleEditorCard {
            VStack(alignment: .leading, spacing: 10) {
                timeHeader(
                    title: wakeOnly ? "WAKE ONLY ALARM" : "WAKE UP TIME",
                    symbol: wakeOnly ? "clock.fill" : "sun.max.fill",
                    time: formatTime(hour: draft.wakeHour, minute: draft.wakeMinute),
                    color: Color(red: 1, green: 0.82, blue: 0.54)
                )

                ScheduleTimeWheelPicker(hour: $draft.wakeHour, minute: $draft.wakeMinute)
                    .accessibilityIdentifier(wakeOnly ? "\(prefix).wakeOnlyWheel" : "\(prefix).wakeWheel")

                divider
                FinalWakeAlarmToggle(
                    isOn: $draft.finalWakeAlarmEnabled,
                    gentleMinutes: draft.gentleWakeLeadMinutes,
                    identifier: "\(prefix).finalWakeAlarm"
                )
                divider
                SleepWakeUpWindowRow(minutes: $draft.gentleWakeLeadMinutes, identifier: "\(prefix).wakeUpWindow")
                divider
                quickAdjust

                if wakeOnly {
                    divider
                    HStack {
                        Text("Occurrence")
                            .font(AppFont.inter(size: 13, relativeTo: .subheadline))
                            .foregroundStyle(Color.white.opacity(0.75))
                        Spacer()
                        Text(occurrenceLabel)
                            .font(AppFont.inter(size: 13, relativeTo: .subheadline, weight: .semibold))
                            .foregroundStyle(Color(red: 0.72, green: 0.58, blue: 1))
                            .accessibilityIdentifier("\(prefix).wakeOnlyExplanation")
                    }
                    divider
                    soundSelection
                }
            }
        }
    }

    private var divider: some View {
        Divider().overlay(Color(red: 0.35, green: 0.28, blue: 0.60).opacity(0.30))
    }

    private func timeHeader(title: String, symbol: String, time: String, color: Color) -> some View {
        HStack {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(title)
                .font(AppFont.inter(size: 12, relativeTo: .caption, weight: .bold))
                .tracking(1.0)
                .foregroundStyle(color)
            Spacer()
            Text(time)
                .font(AppFont.latoBold(size: 18, relativeTo: .headline))
                .foregroundStyle(.white)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var quickAdjust: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                quickAdjustLabel
                Spacer()
                quickSteps
            }
            VStack(alignment: .leading) {
                quickAdjustLabel
                quickSteps
            }
            VStack(alignment: .leading) {
                quickAdjustLabel
                quickStepButton("-15m", delta: -15)
                quickStepButton("+15m", delta: 15)
                quickStepButton("+30m", delta: 30)
            }
        }
    }

    private var quickAdjustLabel: some View {
        Text("Quick adjust")
            .font(AppFont.inter(size: 13, relativeTo: .footnote))
            .foregroundStyle(Color.white.opacity(0.65))
    }

    private var quickSteps: some View {
        HStack(spacing: 8) {
            quickStepButton("-15m", delta: -15)
            quickStepButton("+15m", delta: 15)
            quickStepButton("+30m", delta: 30)
        }
    }

    private var occurrenceLabel: String {
        if let oneTimeDate = draft.oneTimeDate {
            let calendar = Calendar.current
            let period = draft.wakeHour < 12 ? "Morning" : (draft.wakeHour < 17 ? "Afternoon" : "Evening")
            if calendar.isDateInTomorrow(oneTimeDate) {
                return "Tomorrow \(period) (One-Time)"
            } else if calendar.isDateInToday(oneTimeDate) {
                return "Today \(period) (One-Time)"
            } else {
                return "\(oneTimeDate.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())) (One-Time)"
            }
        } else if draft.repeatWeekdaysMask != 0 {
            return "Repeats on selected days"
        } else {
            return "Next occurrence (One-Time)"
        }
    }

    private func quickStepButton(_ title: String, delta: Int) -> some View {
        Button {
            adjustWakeTime(by: delta)
        } label: {
            Text(title)
                .font(AppFont.inter(size: 12, relativeTo: .caption, weight: .semibold))
                .foregroundStyle(Color(red: 0.82, green: 0.74, blue: 1))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("\(prefix).quickStep.\(delta > 0 ? "plus" : "minus")\(abs(delta))")
    }

    private func adjustWakeTime(by deltaMinutes: Int) {
        let totalMinutes = (draft.wakeHour * 60 + draft.wakeMinute + deltaMinutes) % (24 * 60)
        let nonNegativeMinutes = (totalMinutes + 24 * 60) % (24 * 60)
        draft.wakeHour = nonNegativeMinutes / 60
        draft.wakeMinute = nonNegativeMinutes % 60
        if draft.isWakeOnly {
            draft.updateWakeOnlyNextOccurrence()
        }
        AppHaptics.stepAdjustment(
            direction: deltaMinutes > 0 ? .increase : .decrease,
            hapticsEnabled: hapticsEnabled
        )
    }

    private func formatTime(hour: Int, minute: Int) -> String {
        let displayedHour = ((hour + 11) % 12) + 1
        let isPM = hour >= 12
        return String(format: "%d:%02d %@", displayedHour, minute, isPM ? "PM" : "AM")
    }
}
