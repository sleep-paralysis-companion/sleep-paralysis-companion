import Foundation
import SwiftUI

/// The schedule-management screen shown from Home.
///
/// This view deliberately receives values and mutations through closures. The
/// schedule engine can own persistence, collision validation, and device
/// reconciliation without making this screen depend on `AppModel`.
struct AlarmHistoryView: View {
    let schedules: [ScheduleUIModel]
    let maximumScheduleCount: Int
    let tonightScheduleID: UUID?
    let hapticsEnabled: Bool
    let onBack: () -> Void
    let onAdd: () -> Void
    let onEdit: (ScheduleUIModel) -> Void
    let onToggle: (ScheduleUIModel, Bool) -> Void
    let onDelete: (ScheduleUIModel) -> Void
    let onSelectTonight: ((ScheduleUIModel) -> Void)?
    let feedbackMessage: String?
    let onDismissFeedback: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var localSchedules: [ScheduleUIModel]
    @State private var selectedTonightID: UUID?
    @State private var pendingDeletion: ScheduleUIModel?

    init(
        schedules: [ScheduleUIModel],
        maximumScheduleCount: Int = ScheduleUIModel.maximumCount,
        tonightScheduleID: UUID? = nil,
        hapticsEnabled: Bool = true,
        onBack: @escaping () -> Void = {},
        onAdd: @escaping () -> Void = {},
        onEdit: @escaping (ScheduleUIModel) -> Void = { _ in },
        onToggle: @escaping (ScheduleUIModel, Bool) -> Void = { _, _ in },
        onDelete: @escaping (ScheduleUIModel) -> Void = { _ in },
        onSelectTonight: ((ScheduleUIModel) -> Void)? = nil,
        feedbackMessage: String? = nil,
        onDismissFeedback: @escaping () -> Void = {}
    ) {
        self.schedules = schedules
        self.maximumScheduleCount = maximumScheduleCount
        self.tonightScheduleID = tonightScheduleID
        self.hapticsEnabled = hapticsEnabled
        self.onBack = onBack
        self.onAdd = onAdd
        self.onEdit = onEdit
        self.onToggle = onToggle
        self.onDelete = onDelete
        self.onSelectTonight = onSelectTonight
        self.feedbackMessage = feedbackMessage
        self.onDismissFeedback = onDismissFeedback
        _localSchedules = State(initialValue: schedules)
        _selectedTonightID = State(initialValue: tonightScheduleID)
    }

    var body: some View {
        ZStack {
            NightBackground()

            VStack(spacing: 12) {
                navigationControls
                    .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 18 : 24)
                    .padding(.top, 18)
                    .frame(maxWidth: 680)

                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        heading

                        if let feedbackMessage {
                            HStack(alignment: .top, spacing: 8) {
                                AppFeedbackBanner(message: feedbackMessage)
                                Button {
                                    AppHaptics.selectionChanged(hapticsEnabled: hapticsEnabled)
                                    onDismissFeedback()
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 20))
                                        .foregroundStyle(.white.opacity(0.75))
                                        .frame(width: 44, height: 44)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Dismiss message")
                                .accessibilityIdentifier("schedule.history.dismissFeedback")
                            }
                            .padding(.top, 14)
                        }

                        if localSchedules.isEmpty {
                            emptyState
                                .padding(.top, 44)
                        } else {
                            tonightSection
                                .padding(.top, 32)

                            otherSchedulesSection
                                .padding(.top, 30)
                        }

                        if localSchedules.count >= maximumScheduleCount {
                            maximumCountMessage
                                .padding(.top, 24)
                        }
                    }
                    .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 18 : 24)
                    .padding(.bottom, 32)
                    .frame(maxWidth: 680, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .scrollIndicators(.hidden)
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("schedule.alarmHistory")
        .onChange(of: schedules) { _, newValue in
            localSchedules = newValue
        }
        .onChange(of: tonightScheduleID) { _, newValue in
            selectedTonightID = newValue
        }
        .alert(item: $pendingDeletion) { schedule in
            Alert(
                title: Text("Delete \(schedule.name)?"),
                message: Text("This schedule will be removed from your alarm list."),
                primaryButton: .destructive(Text("Delete")) {
                    delete(schedule)
                },
                secondaryButton: .cancel()
            )
        }
    }

    private var navigationControls: some View {
        HStack {
            Button {
                AppHaptics.secondaryCTA(hapticsEnabled: hapticsEnabled)
                onBack()
            } label: {
                Image(systemName: "arrow.left")
                    .font(.system(size: 21, weight: .medium))
                    .frame(width: 48, height: 48)
                    .background(Color.white.opacity(0.07))
                    .clipShape(Circle())
                    .overlay {
                        Circle()
                            .stroke(Color.white.opacity(0.14), lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")
            .accessibilityIdentifier("schedule.history.back")

            Spacer()

            Button {
                AppHaptics.secondaryCTA(hapticsEnabled: hapticsEnabled)
                onAdd()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 28, weight: .regular))
                    .frame(width: 56, height: 56)
                    .background(
                        LinearGradient(
                            colors: [
                                Color(red: 0.43, green: 0.18, blue: 0.94),
                                Color(red: 0.31, green: 0.13, blue: 0.73),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .clipShape(Circle())
                    .shadow(color: Color.purple.opacity(0.45), radius: 14, y: 5)
            }
            .buttonStyle(.plain)
            .disabled(localSchedules.count >= maximumScheduleCount)
            .opacity(localSchedules.count >= maximumScheduleCount ? 0.48 : 1)
            .accessibilityLabel("Add schedule")
            .accessibilityHint(
                localSchedules.count >= maximumScheduleCount
                    ? "The maximum number of schedules has been reached."
                    : "Creates another sleep schedule or wake-only alarm."
            )
            .accessibilityIdentifier("schedule.history.add")
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Alarm History")
                .font(AppFont.latoBold(size: dynamicTypeSize.isAccessibilitySize ? 30 : 32, relativeTo: .largeTitle))
                .tracking(-0.6)
                .padding(.top, 14)
                .accessibilityAddTraits(.isHeader)

            Text("Manage your sleep schedules without\ncreating a new alarm every night.")
                .font(AppFont.inter(size: dynamicTypeSize.isAccessibilitySize ? 17 : 18, relativeTo: .callout))
                .foregroundStyle(Color.white.opacity(0.65))
                .lineSpacing(7)
                .padding(.top, 11)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tonightSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionHeading("Tonight")

            if let tonightSchedule {
                ScheduleHeroCard(
                    schedule: tonightSchedule,
                    onToggle: { setEnabled(tonightSchedule, enabled: $0) },
                    onEdit: { onEdit(tonightSchedule) },
                    onDelete: { pendingDeletion = tonightSchedule }
                )
            } else {
                NightCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Nothing scheduled tonight", systemImage: "moon.zzz.fill")
                            .font(AppTypographyRole.subsectionTitle)
                        Text("Turn on a schedule or add a one-time wake alarm when you need one.")
                            .font(AppTypographyRole.body)
                            .foregroundStyle(Color.white.opacity(0.62))
                    }
                }
            }
        }
    }

    private var otherSchedulesSection: some View {
        let others = localSchedules.filter { $0.id != tonightSchedule?.id }

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Text("OTHER SCHEDULES")
                    .font(AppFont.inter(size: 13, relativeTo: .caption, weight: .semibold))
                    .tracking(1.2)
                    .foregroundStyle(Color.white.opacity(0.58))
                    .fixedSize(horizontal: true, vertical: false)

                Rectangle()
                    .fill(Color.white.opacity(0.14))
                    .frame(height: 1)
                    .accessibilityHidden(true)
            }

            if others.isEmpty {
                Text("Your other schedules will appear here.")
                    .font(AppTypographyRole.body)
                    .foregroundStyle(Color.white.opacity(0.58))
                    .padding(.vertical, 12)
            } else {
                ForEach(Array(others.enumerated()), id: \.element.id) { index, schedule in
                    ScheduleCompactCard(
                        schedule: schedule,
                        accent: accent(for: index),
                        isTonight: schedule.id == tonightSchedule?.id,
                        onToggle: { setEnabled(schedule, enabled: $0) },
                        onEdit: { onEdit(schedule) },
                        onDelete: { pendingDeletion = schedule },
                        onSelectTonight: { selectTonight(schedule) }
                    )
                }
            }
        }
    }

    private var emptyState: some View {
        NightCard {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: "alarm.waves.left.and.right")
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(Color(red: 0.70, green: 0.56, blue: 1))
                    .accessibilityHidden(true)

                Text("No schedules yet")
                    .font(AppTypographyRole.sectionTitle)
                    .accessibilityAddTraits(.isHeader)

                Text("Create a sleep schedule or a one-time wake alarm to make your mornings easier.")
                    .font(AppTypographyRole.body)
                    .foregroundStyle(Color.white.opacity(0.64))

                Button {
                    AppHaptics.secondaryCTA(hapticsEnabled: hapticsEnabled)
                    onAdd()
                } label: {
                    Label("Add a schedule", systemImage: "plus")
                }
                .buttonStyle(AppPrimaryButtonStyle())
                .accessibilityIdentifier("schedule.history.empty.add")
            }
        }
        .accessibilityIdentifier("schedule.history.empty")
    }

    private var maximumCountMessage: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(Color(red: 0.67, green: 0.57, blue: 1))
                .accessibilityHidden(true)
            Text("You can keep up to \(maximumScheduleCount) schedules. Delete one before adding another.")
                .font(AppTypographyRole.footnote)
                .foregroundStyle(Color.white.opacity(0.62))
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("schedule.history.maximumCount")
    }

    private var tonightSchedule: ScheduleUIModel? {
        if let selectedTonightID,
           let match = localSchedules.first(where: { $0.id == selectedTonightID })
        {
            return match
        }
        let today = Calendar.current.startOfDay(for: .now)
        let weekday = Calendar.current.component(.weekday, from: .now)

        let matchingEnabled = localSchedules.filter { schedule in
            guard schedule.isEnabled else { return false }
            if schedule.isWakeOnly {
                if let date = schedule.oneTimeDate {
                    return Calendar.current.isDate(date, inSameDayAs: today)
                }
                return schedule.includes(weekday: weekday)
            }
            return schedule.includes(weekday: weekday)
        }

        if let sleepSchedule = matchingEnabled.first(where: { !$0.isWakeOnly }) {
            return sleepSchedule
        }
        return matchingEnabled.first
    }

    private func selectTonight(_ schedule: ScheduleUIModel) {
        AppHaptics.selectionChanged(hapticsEnabled: hapticsEnabled)
        selectedTonightID = schedule.id
        if let index = localSchedules.firstIndex(where: { $0.id == schedule.id }),
           !localSchedules[index].isEnabled
        {
            localSchedules[index].isEnabled = true
        }
        onSelectTonight?(schedule)
    }

    private func sectionHeading(_ title: String) -> some View {
        HStack(spacing: 14) {
            Text(title)
                .font(AppFont.latoSemiBold(size: 22, relativeTo: .title2))
                .foregroundStyle(Color.white.opacity(0.55))
            Rectangle()
                .fill(Color.white.opacity(0.13))
                .frame(height: 1)
                .accessibilityHidden(true)
        }
    }

    private func delete(_ schedule: ScheduleUIModel) {
        AppHaptics.warning(hapticsEnabled: hapticsEnabled)
        localSchedules.removeAll { $0.id == schedule.id }
        if selectedTonightID == schedule.id {
            selectedTonightID = nil
        }
        onDelete(schedule)
    }

    private func setEnabled(_ schedule: ScheduleUIModel, enabled: Bool) {
        guard let index = localSchedules.firstIndex(where: { $0.id == schedule.id }) else { return }
        localSchedules[index].isEnabled = enabled
        AppHaptics.toggleChanged(isOn: enabled, hapticsEnabled: hapticsEnabled)
        onToggle(localSchedules[index], enabled)
    }

    private func accent(for index: Int) -> Color {
        index.isMultiple(of: 2)
            ? Color(red: 0.35, green: 0.57, blue: 1)
            : Color(red: 1, green: 0.55, blue: 0.20)
    }
}
