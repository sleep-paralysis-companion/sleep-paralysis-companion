@testable import SleepParalysisCompanion
import XCTest

@MainActor
final class Auth42ScheduleTests: XCTestCase {
    private func owner(root: UUID = UUID(), store: UInt64 = 1) -> Auth42Owner {
        Auth42Owner(root: root, store: store, generation: UUID(), operation: UUID())
    }

    func testLateAddMustDrainAndCannotFireAfterSeal() throws {
        let service = Auth42Schedules()
        let first = owner()
        let second = owner()
        let schedule = AlarmSchedule()
        try service.activate(first)
        try service.persist([schedule], owner: first)
        service.holdAdds = true
        try service.reconcile(first)
        service.seal(first)
        XCTAssertThrowsError(try service.retire(first))
        service.completeLateAdds()
        let identifier = try XCTUnwrap(service.manifest(for: first).first?.identifier)
        XCTAssertFalse(service.fire(identifier, owner: first))
        try service.retire(first)
        try service.activate(second)
        try service.persist([schedule], owner: second)
        service.holdAdds = false
        try service.reconcile(second)
        XCTAssertFalse(service.fire(identifier, owner: second))
        XCTAssertEqual(service.counters.add.invoked, service.counters.add.completed)
        XCTAssertEqual(service.counters.cancel.invoked, service.counters.cancel.completed)
    }

    func testResidualRetryAndUnknownLegacyPreserveForeignEvents() throws {
        let service = Auth42Schedules()
        let first = owner()
        let second = owner()
        let schedule = AlarmSchedule()
        try service.activate(first)
        try service.activate(second)
        try service.persist([schedule], owner: first)
        try service.persist([schedule], owner: second)
        try service.reconcile(first)
        try service.reconcile(second)
        let foreign = service.manifest(for: second)
        service.insertLegacy("unknown", ownership: .unknown)
        service.insertLegacy("shared", ownership: .shared)
        service.failCancellation = true
        XCTAssertThrowsError(try service.retire(first))
        XCTAssertThrowsError(try service.retire(first))
        XCTAssertGreaterThan(service.counters.cancel.retried, 0)
        service.failCancellation = false
        try service.retire(first)
        try service.retire(first)
        XCTAssertEqual(service.manifest(for: second), foreign)
        XCTAssertEqual(service.legacy["unknown"], .unknown)
        XCTAssertEqual(service.legacy["shared"], .shared)
    }

    func testReturnUsesSavedSchedulesAndCurrentPermissionWithoutPrompt() throws {
        let service = Auth42Schedules()
        let root = UUID()
        let first = owner(root: root)
        let returning = owner(root: root)
        try service.activate(first)
        try service.persist([AlarmSchedule()], owner: first)
        try service.reconcile(first)
        try service.retire(first)
        service.notificationsAuthorized = false
        service.alarmsAuthorized = false
        try service.activate(returning)
        try service.reconcile(returning)
        XCTAssertEqual(service.saved(returning).count, 1)
        XCTAssertTrue(service.manifest(for: returning).isEmpty)
        XCTAssertEqual(service.counters.permissionRequests, 0)
    }

    func testInvalidSavePreservesPriorSchedules() throws {
        let service = Auth42Schedules()
        let principal = owner()
        try service.activate(principal)
        let valid = AlarmSchedule()
        try service.persist([valid], owner: principal)
        var invalid = valid
        invalid.name = ""
        XCTAssertThrowsError(try service.persist([invalid], owner: principal))
        XCTAssertEqual(service.saved(principal), [valid])
    }

    func testForeignIdentifierCannotBeOverwrittenOrCancelled() throws {
        let service = Auth42Schedules()
        let first = owner()
        let second = owner()
        try service.activate(first)
        try service.persist([AlarmSchedule()], owner: first)
        service.holdAdds = true
        try service.reconcile(first)
        let intended = try XCTUnwrap(service.manifest(for: first).first)
        let foreign = Auth42Schedules.Entry(
            owner: second,
            scheduleID: intended.scheduleID,
            role: intended.role,
            identifier: intended.identifier,
            clock: intended.clock
        )
        service.insertSystemEvent(foreign)
        service.completeLateAdds()
        XCTAssertEqual(service.systemEvents[intended.identifier], foreign)
        XCTAssertThrowsError(try service.retire(first))
        XCTAssertEqual(service.systemEvents[intended.identifier], foreign)
        XCTAssertFalse(service.snooze(intended.identifier, owner: first))
    }

    func testRepeatedReconcileDoesNotDuplicateAdds() throws {
        let service = Auth42Schedules()
        let principal = owner()
        try service.activate(principal)
        try service.persist([AlarmSchedule()], owner: principal)
        try service.reconcile(principal)
        let additions = service.counters.add.completed
        try service.reconcile(principal)
        XCTAssertEqual(service.counters.add.completed, additions)
        XCTAssertEqual(service.counters.add.invoked, additions)
        XCTAssertEqual(service.counters.permissionRequests, 0)
    }

    func testWallClockAndSelectiveDeleteWithLegacyAndSnooze() throws {
        let service = Auth42Schedules()
        let first = owner()
        try service.activate(first)
        let sunday = AlarmSchedule(bedtimeHour: 0, bedtimeMinute: 5, weekdaysMask: 1)
        let early = AlarmSchedule(
            kind: .wakeOnlyRecurring,
            bedtimeHour: nil,
            bedtimeMinute: nil,
            wakeHour: 0,
            wakeMinute: 5,
            weekdaysMask: 1,
            bedtimeReminderLeadMinutes: nil
        )
        // Separate the two previous-day lead minutes.
        var adjusted = early
        adjusted.wakeReminderLeadMinutes = 10
        try service.persist([sunday, adjusted], owner: first)
        try service.reconcile(first)
        let entries = service.manifest(for: first)
        let bedtime = try XCTUnwrap(entries.first { $0.role == .bedtimeReminder })
        let gentle = try XCTUnwrap(entries.first { $0.scheduleID == early.id && $0.role == .gentleWake })
        XCTAssertTrue(bedtime.clock.weekdays == [7] && bedtime.clock.hour == 23 && bedtime.clock.minute == 50)
        XCTAssertTrue(gentle.clock.weekdays == [7] && gentle.clock.hour == 23 && gentle.clock.minute == 55)
        XCTAssertTrue(entries.allSatisfy { $0.clock.date == nil })
        let untouched = entries.filter { $0.scheduleID == early.id }
        service.now = service.now.addingTimeInterval(86400)
        try service.reconcile(first)
        XCTAssertEqual(service.counters.add.invoked, entries.count)
        try service.persist([adjusted], owner: first)
        try service.reconcile(first)
        XCTAssertTrue(service.manifest(for: first) == untouched)
        XCTAssertEqual(service.counters.cancel.completed, entries.count - untouched.count)
        XCTAssertTrue(service.fire(gentle.identifier, owner: first))
        XCTAssertTrue(service.snooze(gentle.identifier, owner: first))
        XCTAssertFalse(service.snooze(gentle.identifier, owner: first))
        XCTAssertTrue(service.backup(for: gentle.identifier) == gentle)
        service.insertLegacy("owned", ownership: .owned(first))
        try service.retire(first)
        XCTAssertTrue(service.legacy.isEmpty && service.backup(for: gentle.identifier) == nil)
        XCTAssertFalse(service.fire(gentle.identifier, owner: first))
        XCTAssertEqual(service.counters.fire.completed, 1)
        XCTAssertEqual(service.counters.snooze.completed, 1)
    }

    func testPreferenceAndPastOneTimeAreReevaluatedForReturningStore() throws {
        let service = Auth42Schedules()
        let first = owner()
        let returning = owner(root: first.root)
        try service.activate(first)
        let past = AlarmLocalDate(date: service.now).addingDays(-10)
        let expired = AlarmSchedule(
            kind: .wakeOnlyOneTime,
            bedtimeHour: nil,
            bedtimeMinute: nil,
            weekdaysMask: 0,
            oneTimeDate: past,
            bedtimeReminderLeadMinutes: nil
        )
        let enabled = AlarmSchedule()
        let disabled = AlarmSchedule(isEnabled: false)
        try service.persist([enabled, disabled, expired], owner: first)
        try service.setBedtimeEnabled(false, owner: first)
        let original = service.manifest(for: first)
        XCTAssertEqual(original.count, 2)
        try service.retire(first)
        try service.activate(returning)
        try service.reconcile(returning)
        let current = service.manifest(for: returning)
        XCTAssertTrue(current.allSatisfy { $0.scheduleID == enabled.id && $0.role != .bedtimeReminder })
        XCTAssertTrue(original.map(\.identifier) == current.map(\.identifier))
        let key = try XCTUnwrap(original.first?.identifier)
        XCTAssertFalse(service.fire(key, owner: first))
        XCTAssertTrue(service.fire(key, owner: returning))
        XCTAssertEqual(service.counters.permissionRequests, 0)
    }
}
