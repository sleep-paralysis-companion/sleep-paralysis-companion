import ActivityKit
@preconcurrency import AlarmKit
import CryptoKit
import Foundation
import SwiftUI

nonisolated struct WakeAlarmMetadata: AlarmMetadata {
    let contentVersion: Int
    let scheduleID: UUID?
    let role: WakeAlarmEventRole?

    init(
        contentVersion: Int,
        scheduleID: UUID? = nil,
        role: WakeAlarmEventRole? = nil
    ) {
        self.contentVersion = contentVersion
        self.scheduleID = scheduleID
        self.role = role
    }
}

protocol WakeAlarmScheduling: Sendable {
    @MainActor func authorizationState() -> AlarmManager.AuthorizationState
    @MainActor func requestAuthorization() async throws -> AlarmManager.AuthorizationState
    @MainActor func alarmIDs() throws -> [UUID]
    @MainActor func schedule(
        id: UUID,
        configuration: AlarmManager.AlarmConfiguration<WakeAlarmMetadata>
    ) async throws -> UUID
    @MainActor func cancel(id: UUID) throws
}

struct SystemWakeAlarmScheduler: WakeAlarmScheduling {
    @MainActor
    func authorizationState() -> AlarmManager.AuthorizationState {
        AlarmManager.shared.authorizationState
    }

    @MainActor
    func requestAuthorization() async throws -> AlarmManager.AuthorizationState {
        try await AlarmManager.shared.requestAuthorization()
    }

    @MainActor
    func alarmIDs() throws -> [UUID] {
        try AlarmManager.shared.alarms.map(\.id)
    }

    @MainActor
    func schedule(
        id: UUID,
        configuration: AlarmManager.AlarmConfiguration<WakeAlarmMetadata>
    ) async throws -> UUID {
        try await AlarmManager.shared.schedule(id: id, configuration: configuration).id
    }

    @MainActor
    func cancel(id: UUID) throws {
        try AlarmManager.shared.cancel(id: id)
    }
}

private nonisolated enum WakeAlarmReconciliationError: Error {
    case verificationFailed
}

@MainActor
final class WakeAlarmServiceGate {
    private let scheduler: any WakeAlarmScheduling
    private let soundResolver: (@Sendable (AlarmAudioSelection?) -> SystemAudioAssetResolution?)?

    nonisolated init(
        scheduler: any WakeAlarmScheduling = SystemWakeAlarmScheduler(),
        soundResolver: (@Sendable (AlarmAudioSelection?) -> SystemAudioAssetResolution?)? = nil
    ) {
        self.scheduler = scheduler
        self.soundResolver = soundResolver
    }

    // Alarm reconciliation intentionally handles several independent failure states.
    // swiftlint:disable cyclomatic_complexity
    func reconcile(
        schedule: SleepSchedule,
        preference: AlarmPreference
    ) async -> (AlarmPreference, WakeAlarmSchedulingOutcome) {
        guard let plan = WakeAlarmPlanner.plan(for: schedule) else {
            do {
                try cancelOwnedAlarms(for: preference)
                return (
                    updated(
                        preference,
                        systemState: .notScheduled,
                        result: .none,
                        systemAlarmID: nil
                    ),
                    .notRequested
                )
            } catch {
                return (
                    updated(
                        preference,
                        systemState: .failed,
                        result: .failed,
                        systemAlarmID: preference.systemAlarmID
                    ),
                    .failed
                )
            }
        }

        guard let sound = SystemAudioAssets.resolveAlarmSound(
            requestedFileName: preference.alarmSoundFileName
        ) else {
            do {
                try cancelOwnedAlarms(for: preference)
            } catch {
                return (
                    updated(
                        preference,
                        systemState: .failed,
                        result: .failed,
                        systemAlarmID: preference.systemAlarmID
                    ),
                    .failed
                )
            }
            return (
                updated(
                    preference,
                    systemState: .notScheduled,
                    result: .none,
                    systemAlarmID: nil
                ),
                .audioAssetUnavailable
            )
        }

        var effectivePreference = preference
        if sound.usedFallback {
            effectivePreference.alarmSoundFileName = sound.fileName
        }

        do {
            let authorization = scheduler.authorizationState()
            let requestedAuth = if authorization == .notDetermined {
                try? await scheduler.requestAuthorization()
            } else {
                nil as AlarmManager.AuthorizationState?
            }
            let authorized = authorization == .authorized || requestedAuth == .authorized
            guard authorized else {
                return (
                    updated(
                        effectivePreference,
                        systemState: .denied,
                        result: .denied,
                        systemAlarmID: effectivePreference.systemAlarmID
                    ),
                    .denied
                )
            }

            let existingIDs = try scheduler.alarmIDs()
            let ownedAlarms = existingIDs.filter { alarmID in
                [effectivePreference.id.uuidString, effectivePreference.systemAlarmID]
                    .compactMap(\.self)
                    .contains(alarmID.uuidString)
            }
            if !sound.usedFallback,
               effectivePreference.systemState == .scheduled,
               let systemAlarmID = effectivePreference.systemAlarmID,
               ownedAlarms.count == 1,
               ownedAlarms.contains(where: { $0.uuidString == systemAlarmID })
            {
                return (effectivePreference, .scheduled)
            }

            try cancelOwnedAlarms(for: effectivePreference, alarmIDs: existingIDs)
            let alarmID = try await scheduler.schedule(
                id: effectivePreference.id,
                configuration: WakeAlarmConfiguration.make(for: plan, soundName: sound.fileName)
            )
            var verified = (try? scheduler.alarmIDs().contains {
                $0.uuidString == alarmID.uuidString
            }) ?? false
            if !verified {
                for delay in [50_000_000, 100_000_000, 150_000_000] {
                    try? await Task.sleep(nanoseconds: UInt64(delay))
                    if (try? scheduler.alarmIDs().contains { $0.uuidString == alarmID.uuidString }) == true {
                        verified = true
                        break
                    }
                }
            }
            guard verified else {
                try? scheduler.cancel(id: alarmID)
                return (
                    updated(
                        effectivePreference,
                        systemState: .failed,
                        result: .failed,
                        systemAlarmID: nil
                    ),
                    .failed
                )
            }

            return (
                updated(
                    effectivePreference,
                    systemState: .scheduled,
                    result: .success,
                    systemAlarmID: alarmID.uuidString
                ),
                sound.usedFallback ? .fallbackScheduled : .scheduled
            )
        } catch {
            return (
                updated(
                    effectivePreference,
                    systemState: .failed,
                    result: .failed,
                    systemAlarmID: nil
                ),
                .failed
            )
        }
    }

    /// Reconciles every AlarmKit event owned by one named schedule.
    ///
    /// A full schedule can own two independent alarms: gentle audio before
    /// wake-up and a distinct final wake alert. The IDs are role-specific and
    /// remain stable across edits, so reconciling one schedule never cancels a
    /// different schedule's alarms.
    func reconcile(
        schedule: AlarmSchedule,
        state: AlarmScheduleSchedulingState
    ) async -> (AlarmScheduleSchedulingState, WakeAlarmSchedulingOutcome) {
        let state = normalizedState(for: schedule, state: state)
        let plans = WakeAlarmPlanner.plans(for: schedule)

        guard !plans.isEmpty else {
            let cancelResult = cancelOwnedAlarmsTrackingRemaining(for: schedule, state: state)
            if cancelResult.hadError {
                return (
                    updated(
                        state,
                        scheduleID: schedule.id,
                        alarmIDs: (
                            gentleAlarmID: cancelResult.gentleAlarmID,
                            finalAlarmID: cancelResult.finalAlarmID
                        ),
                        systemState: .failed,
                        result: .failed
                    ),
                    .failed
                )
            }
            return (
                updated(
                    state,
                    scheduleID: schedule.id,
                    alarmIDs: (gentleAlarmID: nil, finalAlarmID: nil),
                    systemState: .notScheduled,
                    result: .none
                ),
                .notRequested
            )
        }

        let resolvedSound = if let soundResolver {
            soundResolver(schedule.wakeAudio)
        } else {
            resolveAlarmSound(for: schedule.wakeAudio)
        }
        guard let sound = resolvedSound else {
            let cancelResult = cancelOwnedAlarmsTrackingRemaining(for: schedule, state: state)
            if cancelResult.hadError {
                return (
                    updated(
                        state,
                        scheduleID: schedule.id,
                        alarmIDs: (
                            gentleAlarmID: cancelResult.gentleAlarmID,
                            finalAlarmID: cancelResult.finalAlarmID
                        ),
                        systemState: .failed,
                        result: .failed
                    ),
                    .failed
                )
            }
            return (
                updated(
                    state,
                    scheduleID: schedule.id,
                    alarmIDs: (gentleAlarmID: nil, finalAlarmID: nil),
                    systemState: .needsAttention,
                    result: .failed
                ),
                .audioAssetUnavailable
            )
        }
        let soundName = sound.fileName

        do {
            let authorization = scheduler.authorizationState()
            let requestedAuth = if authorization == .notDetermined {
                try? await scheduler.requestAuthorization()
            } else {
                nil as AlarmManager.AuthorizationState?
            }
            let authorized = authorization == .authorized || requestedAuth == .authorized
            guard authorized else {
                return (
                    updated(
                        state,
                        scheduleID: schedule.id,
                        alarmIDs: (gentleAlarmID: state.gentleAlarmID, finalAlarmID: state.finalAlarmID),
                        systemState: .denied,
                        result: .denied
                    ),
                    .denied
                )
            }

            let existingIDs = try scheduler.alarmIDs()
            let ownedIDs = ownedAlarmIDs(for: schedule, state: state)
            let externalIDs = Set(existingIDs.map(\.uuidString)).subtracting(ownedIDs)
            try cancelOwnedAlarms(for: schedule, state: state, alarmIDs: existingIDs)

            var scheduledIDs: [String: String] = [:]
            do {
                for plan in plans {
                    let preferredID = persistedAlarmID(for: plan.role, state: state)
                        ?? deterministicAlarmID(scheduleID: schedule.id, role: plan.role)
                    let alarmID = externalIDs.contains(preferredID.uuidString) ? UUID() : preferredID
                    let scheduledID = try await scheduler.schedule(
                        id: alarmID,
                        configuration: WakeAlarmConfiguration.make(
                            for: plan,
                            soundName: soundName,
                            scheduleID: schedule.id
                        )
                    )
                    var verified = (try? scheduler.alarmIDs().contains {
                        $0.uuidString == scheduledID.uuidString
                    }) ?? false
                    if !verified {
                        for delay in [50_000_000, 100_000_000, 150_000_000] {
                            try? await Task.sleep(nanoseconds: UInt64(delay))
                            let found = (try? scheduler.alarmIDs().contains {
                                $0.uuidString == scheduledID.uuidString
                            }) == true
                            if found {
                                verified = true
                                break
                            }
                        }
                    }
                    guard verified else {
                        try? scheduler.cancel(id: scheduledID)
                        throw WakeAlarmReconciliationError.verificationFailed
                    }
                    scheduledIDs[plan.role.rawValue] = scheduledID.uuidString
                }
            } catch {
                for alarmID in scheduledIDs.values {
                    if let id = UUID(uuidString: alarmID) {
                        try? scheduler.cancel(id: id)
                    }
                }
                return (
                    updated(
                        state,
                        scheduleID: schedule.id,
                        alarmIDs: (gentleAlarmID: nil, finalAlarmID: nil),
                        systemState: .failed,
                        result: .failed
                    ),
                    .failed
                )
            }

            return (
                updated(
                    state,
                    scheduleID: schedule.id,
                    alarmIDs: (
                        gentleAlarmID: scheduledIDs[WakeAlarmEventRole.gentleAudio.rawValue],
                        finalAlarmID: scheduledIDs[WakeAlarmEventRole.finalWake.rawValue]
                    ),
                    systemState: .scheduled,
                    result: .success
                ),
                sound.usedFallback ? .fallbackScheduled : .scheduled
            )
        } catch {
            return (
                updated(
                    state,
                    scheduleID: schedule.id,
                    alarmIDs: (gentleAlarmID: state.gentleAlarmID, finalAlarmID: state.finalAlarmID),
                    systemState: .failed,
                    result: .failed
                ),
                .failed
            )
        }
    }

    /// Cancels only this schedule's AlarmKit events, including both role IDs.
    func cancel(
        schedule: AlarmSchedule,
        state: AlarmScheduleSchedulingState
    ) async -> AlarmScheduleSchedulingState {
        let state = normalizedState(for: schedule, state: state)
        let cancelResult = cancelOwnedAlarmsTrackingRemaining(for: schedule, state: state)
        if cancelResult.hadError {
            return updated(
                state,
                scheduleID: schedule.id,
                alarmIDs: (
                    gentleAlarmID: cancelResult.gentleAlarmID,
                    finalAlarmID: cancelResult.finalAlarmID
                ),
                systemState: .failed,
                result: .failed
            )
        }
        return updated(
            state,
            scheduleID: schedule.id,
            alarmIDs: (gentleAlarmID: nil, finalAlarmID: nil),
            systemState: .notScheduled,
            result: .none
        )
    }

    // swiftlint:enable cyclomatic_complexity

    private func normalizedState(
        for schedule: AlarmSchedule,
        state: AlarmScheduleSchedulingState
    ) -> AlarmScheduleSchedulingState {
        guard state.scheduleID == schedule.id else {
            return AlarmScheduleSchedulingState(scheduleID: schedule.id)
        }
        return state
    }

    private func persistedAlarmID(
        for role: WakeAlarmEventRole,
        state: AlarmScheduleSchedulingState
    ) -> UUID? {
        switch role {
        case .gentleAudio:
            state.gentleAlarmID.flatMap(UUID.init(uuidString:))
        case .finalWake:
            state.finalAlarmID.flatMap(UUID.init(uuidString:))
        }
    }

    private func ownedAlarmIDs(
        for schedule: AlarmSchedule,
        state: AlarmScheduleSchedulingState
    ) -> Set<String> {
        var result = Set(state.systemAlarmIDs)
        // The legacy single-alarm bridge used the schedule UUID itself. Keep
        // that identifier in this schedule's ownership set while stores move
        // to the two role-specific IDs.
        result.insert(schedule.id.uuidString)
        result.insert(
            deterministicAlarmID(scheduleID: schedule.id, role: .gentleAudio).uuidString
        )
        result.insert(
            deterministicAlarmID(scheduleID: schedule.id, role: .finalWake).uuidString
        )
        return result
    }

    private func cancelOwnedAlarms(
        for schedule: AlarmSchedule,
        state: AlarmScheduleSchedulingState,
        alarmIDs: [UUID]? = nil
    ) throws {
        let ownedIDs = ownedAlarmIDs(for: schedule, state: state)
        let current = try alarmIDs ?? scheduler.alarmIDs()
        for alarmID in current where ownedIDs.contains(alarmID.uuidString) {
            try scheduler.cancel(id: alarmID)
        }
    }

    private struct AlarmCancellation {
        let gentleAlarmID: String?
        let finalAlarmID: String?
        let hadError: Bool
    }

    private func cancelOwnedAlarmsTrackingRemaining(
        for schedule: AlarmSchedule,
        state: AlarmScheduleSchedulingState,
        alarmIDs: [UUID]? = nil
    ) -> AlarmCancellation {
        let current: [UUID]
        do {
            current = try alarmIDs ?? scheduler.alarmIDs()
        } catch {
            return AlarmCancellation(
                gentleAlarmID: state.gentleAlarmID,
                finalAlarmID: state.finalAlarmID,
                hadError: true
            )
        }

        let ownedIDs = ownedAlarmIDs(for: schedule, state: state)
        let deterministicGentle = deterministicAlarmID(scheduleID: schedule.id, role: .gentleAudio).uuidString
        let deterministicFinal = deterministicAlarmID(scheduleID: schedule.id, role: .finalWake).uuidString
        let gentleIDs = Set([state.gentleAlarmID, deterministicGentle].compactMap(\.self))
        let finalIDs = Set([state.finalAlarmID, deterministicFinal, schedule.id.uuidString].compactMap(\.self))

        var failedIDs: Set<String> = []
        var hadError = false
        for alarmID in current where ownedIDs.contains(alarmID.uuidString) {
            do {
                try scheduler.cancel(id: alarmID)
            } catch {
                hadError = true
                failedIDs.insert(alarmID.uuidString)
            }
        }

        let remainingGentle = failedIDs.first(where: { gentleIDs.contains($0) })
        let remainingFinal = failedIDs.first(where: { finalIDs.contains($0) })
        return AlarmCancellation(gentleAlarmID: remainingGentle, finalAlarmID: remainingFinal, hadError: hadError)
    }

    nonisolated static func deterministicAlarmID(
        scheduleID: UUID,
        role: WakeAlarmEventRole
    ) -> UUID {
        let input = Data("sleepcompanion.alarm.\(scheduleID.uuidString).\(role.rawValue)".utf8)
        let digest = Array(SHA256.hash(data: input))
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        ))
    }

    private func deterministicAlarmID(
        scheduleID: UUID,
        role: WakeAlarmEventRole
    ) -> UUID {
        Self.deterministicAlarmID(scheduleID: scheduleID, role: role)
    }

    private func resolveAlarmSound(for selection: AlarmAudioSelection?) -> SystemAudioAssetResolution? {
        let requestedFileName: String? = if let selection, selection.isAvailableOnThisDevice {
            switch selection.reference {
            case let .bundled(resourceName):
                selection.localFileName ?? resourceName
            case .catalog, .personal:
                selection.localFileName
            }
        } else {
            nil
        }

        guard let resolved = SystemAudioAssets.resolveAlarmSound(requestedFileName: requestedFileName) else {
            return nil
        }

        let isFallback = resolved.usedFallback || (
            selection != nil
                && resolved.fileName == SystemAudioAssets.defaultAlarmFileName
                && requestedFileName != SystemAudioAssets.defaultAlarmFileName
        )

        return SystemAudioAssetResolution(fileName: resolved.fileName, usedFallback: isFallback)
    }

    private func updated(
        _ state: AlarmScheduleSchedulingState,
        scheduleID: UUID,
        alarmIDs: (gentleAlarmID: String?, finalAlarmID: String?),
        systemState: AlarmSystemState,
        result: AlarmScheduleResult
    ) -> AlarmScheduleSchedulingState {
        AlarmScheduleSchedulingState(
            scheduleID: scheduleID,
            gentleAlarmID: alarmIDs.gentleAlarmID,
            finalAlarmID: alarmIDs.finalAlarmID,
            systemState: systemState,
            lastScheduleResult: result,
            updatedAt: Date(),
            revision: state.revision + 1
        )
    }

    private func cancelOwnedAlarms(
        for preference: AlarmPreference,
        alarmIDs: [UUID]? = nil
    ) throws {
        let ownedIDs = Set(
            [preference.id.uuidString, preference.systemAlarmID]
                .compactMap(\.self)
        )
        let current = try alarmIDs ?? scheduler.alarmIDs()
        for alarmID in current where ownedIDs.contains(alarmID.uuidString) {
            try scheduler.cancel(id: alarmID)
        }
    }

    private func updated(
        _ preference: AlarmPreference,
        systemState: AlarmSystemState,
        result: AlarmScheduleResult,
        systemAlarmID: String?
    ) -> AlarmPreference {
        var value = preference
        value.systemAlarmID = systemAlarmID
        value.systemState = systemState
        value.lastScheduleResult = result
        value.updatedAt = Date()
        value.revision += 1
        return value
    }
}

@MainActor
private enum WakeAlarmConfiguration {
    static func make(
        for plan: WakeAlarmPlan,
        soundName: String,
        scheduleID: UUID? = nil
    ) -> AlarmManager.AlarmConfiguration<WakeAlarmMetadata> {
        let stopButton = AlarmButton(
            text: "Stop",
            textColor: .white,
            systemImageName: "stop.fill"
        )
        let alertTitle: LocalizedStringResource = plan.role == .finalWake ? "Wake up" : "Gentle wake-up"

        let presentation: AlarmPresentation
        let countdownDuration: Alarm.CountdownDuration?

        if let snoozeMinutes = plan.snoozeMinutes, snoozeMinutes > 0 {
            let snoozeButton = AlarmButton(
                text: "Snooze",
                textColor: .white,
                systemImageName: "moon.zzz.fill"
            )
            let alert = AlarmPresentation.Alert(
                title: alertTitle,
                stopButton: stopButton,
                secondaryButton: snoozeButton,
                secondaryButtonBehavior: .countdown
            )
            let countdown = AlarmPresentation.Countdown(
                title: alertTitle,
                pauseButton: AlarmButton(
                    text: "Pause",
                    textColor: .white,
                    systemImageName: "pause.fill"
                )
            )
            let paused = AlarmPresentation.Paused(
                title: "Paused",
                resumeButton: AlarmButton(
                    text: "Resume",
                    textColor: .white,
                    systemImageName: "play.fill"
                )
            )
            presentation = AlarmPresentation(
                alert: alert,
                countdown: countdown,
                paused: paused
            )
            let snoozeDuration = TimeInterval(snoozeMinutes * 60)
            countdownDuration = Alarm.CountdownDuration(
                preAlert: nil,
                postAlert: snoozeDuration
            )
        } else {
            let alert = AlarmPresentation.Alert(
                title: alertTitle,
                stopButton: stopButton,
                secondaryButton: nil,
                secondaryButtonBehavior: nil
            )
            presentation = AlarmPresentation(alert: alert)
            countdownDuration = nil
        }

        let attributes = AlarmAttributes<WakeAlarmMetadata>(
            presentation: presentation,
            metadata: WakeAlarmMetadata(
                contentVersion: 1,
                scheduleID: scheduleID ?? plan.scheduleID,
                role: plan.role
            ),
            tintColor: .indigo
        )
        let time = Alarm.Schedule.Relative.Time(hour: plan.hour, minute: plan.minute)
        let schedule: Alarm.Schedule
        if let fixedDate = fixedDate(for: plan) {
            schedule = .fixed(fixedDate)
        } else {
            let repeats: Alarm.Schedule.Relative.Recurrence = plan.weekdays.isEmpty
                ? .never
                : .weekly(plan.weekdays.map(localeWeekday))
            schedule = .relative(
                .init(
                    time: time,
                    repeats: repeats
                )
            )
        }

        return AlarmManager.AlarmConfiguration(
            countdownDuration: countdownDuration,
            schedule: schedule,
            attributes: attributes,
            sound: .named(soundName)
        )
    }

    private static func fixedDate(for plan: WakeAlarmPlan) -> Date? {
        guard let localDate = plan.date,
              let date = localDate.date()
        else {
            return nil
        }
        var components = Calendar.current.dateComponents(
            [.year, .month, .day],
            from: date
        )
        components.hour = plan.hour
        components.minute = plan.minute
        components.second = 0
        return Calendar.current.date(from: components)
    }

    private static func localeWeekday(_ calendarWeekday: Int) -> Locale.Weekday {
        switch calendarWeekday {
        case 1: .sunday
        case 2: .monday
        case 3: .tuesday
        case 4: .wednesday
        case 5: .thursday
        case 6: .friday
        default: .saturday
        }
    }
}

#if DEBUG && SPC_ENV_DEVELOPMENT && targetEnvironment(simulator)
    @MainActor
    final class UITestMeWakeAlarmScheduler: WakeAlarmScheduling {
        private var scheduledIDs: Set<UUID> = []

        func authorizationState() -> AlarmManager.AuthorizationState {
            .authorized
        }

        func requestAuthorization() async throws -> AlarmManager.AuthorizationState {
            .authorized
        }

        func alarmIDs() throws -> [UUID] {
            Array(scheduledIDs)
        }

        func schedule(
            id: UUID,
            configuration _: AlarmManager.AlarmConfiguration<WakeAlarmMetadata>
        ) async throws -> UUID {
            scheduledIDs.insert(id)
            return id
        }

        func cancel(id: UUID) throws {
            scheduledIDs.remove(id)
        }
    }
#endif
