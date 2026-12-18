import Foundation

nonisolated struct WakeAlarmService: Sendable {
    private let gate: WakeAlarmServiceGate

    init(
        scheduler: any WakeAlarmScheduling = SystemWakeAlarmScheduler(),
        soundResolver: (@Sendable (AlarmAudioSelection?) -> SystemAudioAssetResolution?)? = nil
    ) {
        self.gate = WakeAlarmServiceGate(scheduler: scheduler, soundResolver: soundResolver)
    }

    static func deterministicAlarmID(
        scheduleID: UUID,
        role: WakeAlarmEventRole
    ) -> UUID {
        WakeAlarmServiceGate.deterministicAlarmID(scheduleID: scheduleID, role: role)
    }

    func reconcile(
        schedule: SleepSchedule,
        preference: AlarmPreference
    ) async -> (AlarmPreference, WakeAlarmSchedulingOutcome) {
        await gate.reconcile(schedule: schedule, preference: preference)
    }

    func reconcile(
        schedule: AlarmSchedule,
        state: AlarmScheduleSchedulingState
    ) async -> (AlarmScheduleSchedulingState, WakeAlarmSchedulingOutcome) {
        await gate.reconcile(schedule: schedule, state: state)
    }

    func cancel(
        schedule: AlarmSchedule,
        state: AlarmScheduleSchedulingState
    ) async -> AlarmScheduleSchedulingState {
        await gate.cancel(schedule: schedule, state: state)
    }
}
