import SwiftUI

struct ScheduleHeroCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let schedule: ScheduleUIModel
    let onToggle: (Bool) -> Void
    let onEdit: () -> Void
    let onDelete: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) {
                    heroIdentityButton
                    HStack(spacing: 12) {
                        ScheduleToggle(isOn: schedule.isEnabled, action: onToggle)
                        if let onDelete {
                            heroDeleteButton(onDelete: onDelete)
                        }
                    }
                }
            } else {
                HStack(spacing: 12) {
                    heroIdentityButton
                    ScheduleToggle(isOn: schedule.isEnabled, action: onToggle)
                    if let onDelete {
                        heroDeleteButton(onDelete: onDelete)
                    }
                }
            }

            Button(action: onEdit) {
                VStack(alignment: .leading, spacing: 0) {
                    if schedule.isWakeOnly {
                        wakeOnlyHeroTime
                    } else {
                        sleepHeroTime
                    }

                    scheduleSummary(schedule)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.09, green: 0.08, blue: 0.29),
                    Color(red: 0.06, green: 0.06, blue: 0.22),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("schedule.history.hero.\(schedule.id.uuidString)")
    }

    private var heroIdentityButton: some View {
        Button(action: onEdit) {
            HStack(spacing: 12) {
                ScheduleIconBadge(
                    systemImage: schedule.isWakeOnly ? "clock" : "moon.fill",
                    tint: Color(red: 0.74, green: 0.64, blue: 1),
                    background: Color(red: 0.22, green: 0.10, blue: 0.48)
                )

                VStack(alignment: .leading, spacing: 8) {
                    Text(schedule.name)
                        .font(AppFont.latoSemiBold(size: 20, relativeTo: .title3))
                        .fixedSize(horizontal: false, vertical: true)

                    Text(schedule.isEnabled ? "ON TONIGHT" : "OFF")
                        .font(AppFont.inter(size: 13, relativeTo: .caption, weight: .medium))
                        .tracking(0.5)
                        .foregroundStyle(schedule.isEnabled ? Color.green : Color.white.opacity(0.58))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.clear)
                        .clipShape(Capsule())
                        .overlay {
                            Capsule()
                                .stroke(
                                    schedule.isEnabled ? Color.green.opacity(0.58) : Color.white.opacity(0.20),
                                    lineWidth: 1
                                )
                        }
                }

                Spacer(minLength: 8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func heroDeleteButton(onDelete: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: onDelete) {
            Image(systemName: "trash")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.red.opacity(0.85))
                .frame(width: 32, height: 32)
                .background(Color.red.opacity(0.12))
                .clipShape(Circle())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Delete \(schedule.name)")
        .accessibilityIdentifier("schedule.history.hero.delete.\(schedule.id.uuidString)")
    }

    private var sleepHeroTime: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) {
                    ScheduleTimeColumn(title: "Sleep Time", hour: schedule.bedtimeHour, minute: schedule.bedtimeMinute)
                    ScheduleTimeColumn(title: "Wake Time", hour: schedule.wakeHour, minute: schedule.wakeMinute)
                }
            } else {
                HStack(alignment: .bottom, spacing: 10) {
                    ScheduleTimeColumn(title: "Sleep Time", hour: schedule.bedtimeHour, minute: schedule.bedtimeMinute)
                    Text("→")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(Color.white.opacity(0.35))
                        .padding(.bottom, 17)
                        .accessibilityHidden(true)
                    ScheduleTimeColumn(title: "Wake Time", hour: schedule.wakeHour, minute: schedule.wakeMinute)
                }
            }
        }
        .padding(.top, 26)
    }

    private var wakeOnlyHeroTime: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(schedule.oneTimeDate.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "One time")
                .font(AppTypographyRole.subsectionTitle)
                .foregroundStyle(Color.white.opacity(0.56))
            ScheduleTimeColumn(title: "Wake Time", hour: schedule.wakeHour, minute: schedule.wakeMinute)
        }
        .padding(.top, 24)
    }

    private func scheduleSummary(_ schedule: ScheduleUIModel) -> some View {
        HStack(spacing: 10) {
            Image(systemName: schedule.isWakeOnly ? "calendar" : "repeat")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.58))
                .accessibilityHidden(true)
            Text(schedule.isWakeOnly ? "One time" : weekdaySummary(schedule.repeatWeekdaysMask))

            Circle()
                .fill(Color.white.opacity(0.34))
                .frame(width: 4, height: 4)
                .accessibilityHidden(true)

            Image(systemName: "bell.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.58))
                .accessibilityHidden(true)
            Text(reminderSummary(schedule))
        }
        .font(AppFont.inter(size: 13, relativeTo: .footnote))
        .foregroundStyle(Color.white.opacity(0.56))
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 24)
    }
}

struct ScheduleCompactCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let schedule: ScheduleUIModel
    let accent: Color
    let isTonight: Bool
    let onToggle: (Bool) -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onSelectTonight: (() -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) {
                    compactInfoButton
                    HStack(spacing: 12) {
                        ScheduleToggle(isOn: schedule.isEnabled, action: onToggle)
                            .accessibilityIdentifier("schedule.history.toggle.\(schedule.id.uuidString)")
                        Spacer(minLength: 8)
                        compactEditChevron
                    }
                }
            } else {
                HStack(spacing: 12) {
                    compactInfoButton
                    ScheduleToggle(isOn: schedule.isEnabled, action: onToggle)
                        .accessibilityIdentifier("schedule.history.toggle.\(schedule.id.uuidString)")
                    compactEditChevron
                }
            }

            HStack(spacing: 12) {
                if isTonight {
                    HStack(spacing: 5) {
                        Image(systemName: "moon.stars.fill")
                            .font(.system(size: 12))
                        Text("Tonight")
                            .font(AppFont.inter(size: 13, relativeTo: .caption, weight: .semibold))
                    }
                    .foregroundStyle(Color(red: 0.74, green: 0.64, blue: 1))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color(red: 0.22, green: 0.10, blue: 0.48).opacity(0.6))
                    .clipShape(Capsule())
                    .accessibilityIdentifier("schedule.history.badge.tonight.\(schedule.id.uuidString)")
                } else if let onSelectTonight {
                    Button(action: onSelectTonight) {
                        HStack(spacing: 6) {
                            Image(systemName: "moon.fill")
                                .font(.system(size: 12))
                            Text("Set for Tonight")
                                .font(AppFont.inter(size: 13, relativeTo: .caption, weight: .medium))
                        }
                        .foregroundStyle(Color(red: 0.82, green: 0.76, blue: 1.0))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.08))
                        .clipShape(Capsule())
                        .overlay {
                            Capsule()
                                .stroke(Color.white.opacity(0.15), lineWidth: 1)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Set \(schedule.name) for tonight")
                    .accessibilityIdentifier("schedule.history.setTonight.\(schedule.id.uuidString)")
                }

                Spacer()

                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.red.opacity(0.85))
                        .frame(width: 32, height: 32)
                        .background(Color.red.opacity(0.12))
                        .clipShape(Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete \(schedule.name)")
                .accessibilityIdentifier("schedule.history.delete.\(schedule.id.uuidString)")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, minHeight: 116, alignment: .leading)
        .background(Color.white.opacity(0.055))
        .clipShape(RoundedRectangle(cornerRadius: 23, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 23, style: .continuous)
                .stroke(Color.white.opacity(0.11), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("schedule.history.card.\(schedule.id.uuidString)")
    }

    private var compactInfoButton: some View {
        Button(action: onEdit) {
            HStack(alignment: .top, spacing: 14) {
                ScheduleIconBadge(
                    systemImage: schedule.isWakeOnly ? "clock" : "sunrise.fill",
                    tint: accent,
                    background: accent.opacity(0.16)
                )

                VStack(alignment: .leading, spacing: 5) {
                    Text(schedule.name)
                        .font(AppFont.latoSemiBold(size: 18, relativeTo: .headline))
                        .fixedSize(horizontal: false, vertical: true)

                    Text(compactTimeSummary(schedule))
                        .font(AppFont.inter(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(Color.white.opacity(0.62))
                        .fixedSize(horizontal: false, vertical: true)

                    Text(compactDaySummary(schedule))
                        .font(AppFont.inter(size: 14, relativeTo: .footnote))
                        .foregroundStyle(Color.white.opacity(0.48))
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(alignment: .top, spacing: 5) {
                        Image(systemName: "bell.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.44))
                            .accessibilityHidden(true)
                        Text(reminderSummary(schedule))
                            .font(AppFont.inter(size: 13, relativeTo: .footnote))
                            .foregroundStyle(Color.white.opacity(0.48))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var compactEditChevron: some View {
        Button(action: onEdit) {
            Image(systemName: "chevron.down")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.36))
                .frame(width: 28, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Edit \(schedule.name)")
    }
}

private struct ScheduleIconBadge: View {
    let systemImage: String
    let tint: Color
    let background: Color

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 26, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 58, height: 58)
            .background(background)
            .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct ScheduleToggle: View {
    let isOn: Bool
    let action: (Bool) -> Void

    var body: some View {
        Button {
            action(!isOn)
        } label: {
            Capsule()
                .fill(isOn ? Color(red: 0.48, green: 0.20, blue: 0.94) : Color.white.opacity(0.13))
                .frame(width: 52, height: 32)
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle()
                        .fill(.white)
                        .frame(width: 28, height: 28)
                        .padding(2)
                        .shadow(color: .black.opacity(0.28), radius: 3, y: 1)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Schedule")
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isButton)
    }
}

private struct ScheduleTimeColumn: View {
    let title: String
    let hour: Int
    let minute: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(AppFont.inter(size: 14, relativeTo: .footnote, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.54))
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(String(format: "%d:%02d", displayHour, minute))
                    .font(AppFont.latoBold(size: 42, relativeTo: .largeTitle))
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                Text(hour >= 12 ? "PM" : "AM")
                    .font(AppFont.inter(size: 14, relativeTo: .footnote))
                    .foregroundStyle(Color.white.opacity(0.52))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var displayHour: Int {
        let value = hour % 12
        return value == 0 ? 12 : value
    }
}

func weekdaySummary(_ mask: Int) -> String {
    let symbols = Calendar.current.shortStandaloneWeekdaySymbols
    let days = (1 ... 7).compactMap { day -> String? in
        guard mask & (1 << (day - 1)) != 0,
              symbols.indices.contains(day - 1)
        else { return nil }
        return symbols[day - 1]
    }

    if days.count == 7 {
        return "Every day"
    }
    if mask == 0b0011_1110 {
        return "Mon – Fri"
    }
    if mask == 0b0100_0001 {
        return "Sat – Sun"
    }
    return days.joined(separator: " · ")
}

private func reminderSummary(_ schedule: ScheduleUIModel) -> String {
    var details: [String] = []
    if let bedtime = schedule.bedtimeReminderLeadMinutes {
        details.append(bedtime == 0 ? "At bedtime" : "\(bedtime) min before bedtime")
    }
    if let preWake = schedule.preWakeReminderLeadMinutes {
        details.append("\(preWake) min before wake")
    }
    if !schedule.finalWakeAlarmEnabled {
        details.append("Final alarm off")
    }
    return details.isEmpty ? "No reminder" : details.joined(separator: " · ")
}

private func compactTimeSummary(_ schedule: ScheduleUIModel) -> String {
    if schedule.isWakeOnly {
        return timeString(hour: schedule.wakeHour, minute: schedule.wakeMinute)
    }
    return timeString(hour: schedule.bedtimeHour, minute: schedule.bedtimeMinute)
        + " → "
        + timeString(hour: schedule.wakeHour, minute: schedule.wakeMinute)
}

private func compactDaySummary(_ schedule: ScheduleUIModel) -> String {
    if schedule.isWakeOnly {
        return schedule.oneTimeDate?.formatted(date: .abbreviated, time: .omitted) ?? "One time"
    }
    return weekdaySummary(schedule.repeatWeekdaysMask)
}

private func timeString(hour: Int, minute: Int) -> String {
    "\(hour.isMultiple(of: 12) ? 12 : hour % 12):\(String(format: "%02d", minute)) \(hour >= 12 ? "PM" : "AM")"
}
