import CryptoKit
import Foundation
@testable import SleepParalysisCompanion

@MainActor
final class Auth42Schedules {
    enum Failure: Error, Equatable {
        case inactive
        case alreadyActivated
        case duplicateSchedule
        case busy
        case residual
    }

    struct StoreKey: Hashable {
        let root: UUID
        let store: UInt64
    }

    struct WallClock: Codable, Equatable {
        let weekdays: [Int]
        let date: AlarmLocalDate?
        let hour: Int
        let minute: Int
    }

    struct Entry: Codable, Equatable {
        let owner: Auth42Owner
        let scheduleID: UUID
        let role: AlarmEventRole
        let identifier: String
        let clock: WallClock
    }

    enum LegacyOwnership: Equatable {
        case owned(Auth42Owner)
        case shared
        case unknown
    }

    struct Counter: Equatable {
        var invoked = 0
        var completed = 0
        var retried = 0
    }

    struct Counters {
        var add = Counter()
        var cancel = Counter()
        var fire = Counter()
        var snooze = Counter()
        var reconcile = Counter()
        var permissionRequests = 0
    }

    var notificationsAuthorized = true
    var alarmsAuthorized = true
    private var preferences: [StoreKey: Bool] = [:]
    var failNextAdd = false

    func setBedtimeEnabled(_ enabled: Bool, owner: Auth42Owner) throws {
        guard active.contains(owner) else { throw Failure.inactive }
        preferences[StoreKey(root: owner.root, store: owner.store)] = enabled
        try reconcile(owner)
    }

    var now = Date()
    var calendar = Calendar.current
    var failCancellation = false
    var holdAdds = false
    private(set) var counters = Counters()
    private(set) var addCounts: [String: Counter] = [:]
    private(set) var cancelCounts: [String: Counter] = [:]
    private(set) var fireCounts: [String: Counter] = [:]
    private(set) var snoozeCounts: [String: Counter] = [:]
    private(set) var systemEvents: [String: Entry] = [:]
    private(set) var legacy: [String: LegacyOwnership] = [:]
    private var savedByStore: [StoreKey: [AlarmSchedule]] = [:]
    private var manifests: [Auth42Owner: [String: Entry]] = [:]
    private var active: Set<Auth42Owner> = []
    private var activated: Set<UUID> = []
    private var pending: [Entry] = []
    private var failedAdds = Set<String>()
    private var backups: [String: Entry] = [:]
    private var failedCancellations: Set<String> = []

    init() {}

    func activate(_ owner: Auth42Owner) throws {
        guard activated.insert(owner.generation).inserted else { throw Failure.alreadyActivated }
        active.insert(owner)
    }

    func seal(_ owner: Auth42Owner) {
        active.remove(owner)
    }

    func purge(_ owner: Auth42Owner) {
        let store = StoreKey(root: owner.root, store: owner.store)
        preferences[store] = nil
        savedByStore[store] = nil
    }

    func saved(_ owner: Auth42Owner) -> [AlarmSchedule] {
        savedByStore[StoreKey(root: owner.root, store: owner.store)] ?? []
    }

    func persist(_ schedules: [AlarmSchedule], owner: Auth42Owner) throws {
        guard active.contains(owner) else { throw Failure.inactive }
        guard Set(schedules.map(\.id)).count == schedules.count else { throw Failure.duplicateSchedule }
        try AlarmScheduleCollisionValidator.validate(
            schedules, from: AlarmLocalDate(date: now, calendar: calendar), calendar: calendar
        )
        savedByStore[StoreKey(root: owner.root, store: owner.store)] = schedules
    }

    func manifest(for owner: Auth42Owner) -> [Entry] {
        (manifests[owner] ?? [:]).values.sorted { $0.identifier < $1.identifier }
    }

    func reconcile(_ owner: Auth42Owner) throws {
        guard active.contains(owner) else { throw Failure.inactive }
        counters.reconcile.invoked += 1
        guard !pending.contains(where: { $0.owner == owner }) else { throw Failure.busy }
        let desired = desiredEntries(owner)
        var wanted: [String: Entry] = [:]
        for entry in desired {
            guard wanted.updateValue(entry, forKey: entry.identifier) == nil else { throw Failure.residual }
        }
        for entry in manifest(for: owner) where wanted[entry.identifier] != entry {
            try cancel(entry)
        }
        for entry in desired where systemEvents[entry.identifier] != entry {
            try add(entry)
        }
        counters.reconcile.completed += 1
    }

    private func add(_ entry: Entry) throws {
        if pending.contains(where: { $0.identifier == entry.identifier }) {
            throw Failure.busy
        }
        if systemEvents[entry.identifier] != nil || legacy[entry.identifier] != nil {
            throw Failure.residual
        }
        counters.add.invoked += 1
        addCounts[entry.identifier, default: Counter()].invoked += 1
        manifests[entry.owner, default: [:]][entry.identifier] = entry
        if failedAdds.remove(entry.identifier) != nil {
            counters.add.retried += 1
            addCounts[entry.identifier, default: Counter()].retried += 1
        }
        if failNextAdd {
            failNextAdd = false
            failedAdds.insert(entry.identifier)
            throw Failure.residual
        }
        if holdAdds {
            pending.append(entry)
        } else {
            systemEvents[entry.identifier] = entry
            counters.add.completed += 1
            addCounts[entry.identifier, default: Counter()].completed += 1
        }
    }

    func completeLateAdds() {
        let work = pending
        pending.removeAll()
        for entry in work {
            // An admitted OS add may complete after sealing; retirement must cancel it.
            guard systemEvents[entry.identifier] == nil, legacy[entry.identifier] == nil else { continue }
            systemEvents[entry.identifier] = entry
            counters.add.completed += 1
            addCounts[entry.identifier, default: Counter()].completed += 1
        }
    }

    func retire(_ owner: Auth42Owner) throws {
        seal(owner)
        guard !pending.contains(where: { $0.owner == owner }) else { throw Failure.busy }
        for entry in manifest(for: owner) {
            try cancel(entry)
        }
        for (identifier, ownership) in legacy where ownership == .owned(owner) {
            counters.cancel.invoked += 1
            cancelCounts[identifier, default: Counter()].invoked += 1
            if failedCancellations.contains(identifier) {
                counters.cancel.retried += 1
                cancelCounts[identifier, default: Counter()].retried += 1
            }
            if failCancellation {
                failedCancellations.insert(identifier)
                throw Failure.residual
            }
            legacy.removeValue(forKey: identifier)
            failedCancellations.remove(identifier)
            counters.cancel.completed += 1
            cancelCounts[identifier, default: Counter()].completed += 1
        }
        guard manifest(for: owner).isEmpty else { throw Failure.residual }
    }

    func insertSystemEvent(_ entry: Entry) {
        systemEvents[entry.identifier] = entry
    }

    func insertLegacy(_ identifier: String, ownership: LegacyOwnership) {
        legacy[identifier] = ownership
    }

    @discardableResult
    func fire(_ identifier: String, owner: Auth42Owner) -> Bool {
        counters.fire.invoked += 1
        fireCounts[identifier, default: Counter()].invoked += 1
        guard active.contains(owner), let event = manifests[owner]?[identifier],
              event == systemEvents[identifier] else { return false }
        counters.fire.completed += 1
        fireCounts[identifier, default: Counter()].completed += 1
        return true
    }

    @discardableResult
    func snooze(_ identifier: String, owner: Auth42Owner) -> Bool {
        counters.snooze.invoked += 1
        snoozeCounts[identifier, default: Counter()].invoked += 1
        guard active.contains(owner), let event = manifests[owner]?[identifier],
              event == systemEvents[identifier] else { return false }
        guard event.role != .bedtimeReminder, notificationsAuthorized,
              backups[identifier] == nil else { return false }
        backups[identifier] = event
        counters.snooze.completed += 1
        snoozeCounts[identifier, default: Counter()].completed += 1
        return true
    }

    func backup(for identifier: String) -> Entry? {
        backups[identifier]
    }

    private func cancel(_ entry: Entry) throws {
        if let backup = backups[entry.identifier] {
            guard backup == entry else { throw Failure.residual }
            backups[entry.identifier] = nil
        }
        counters.cancel.invoked += 1
        cancelCounts[entry.identifier, default: Counter()].invoked += 1
        if failedCancellations.contains(entry.identifier) {
            counters.cancel.retried += 1
            cancelCounts[entry.identifier, default: Counter()].retried += 1
        }
        if failCancellation {
            failedCancellations.insert(entry.identifier)
            throw Failure.residual
        }
        if let existing = systemEvents[entry.identifier], existing != entry {
            failedCancellations.insert(entry.identifier)
            throw Failure.residual
        }
        guard systemEvents[entry.identifier] != nil else {
            // Missing readback is already withdrawn.
            manifests[entry.owner]?.removeValue(forKey: entry.identifier)
            counters.cancel.completed += 1
            cancelCounts[entry.identifier, default: Counter()].completed += 1
            return
        }
        systemEvents.removeValue(forKey: entry.identifier)
        guard systemEvents[entry.identifier] == nil else { throw Failure.residual }
        manifests[entry.owner]?.removeValue(forKey: entry.identifier)
        failedCancellations.remove(entry.identifier)
        counters.cancel.completed += 1
        cancelCounts[entry.identifier, default: Counter()].completed += 1
    }

    private func desiredEntries(_ owner: Auth42Owner) -> [Entry] {
        let start = AlarmLocalDate(date: now, calendar: calendar)
        let minute = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        let key = StoreKey(root: owner.root, store: owner.store)
        var result: [Entry] = []
        for schedule in saved(owner) where schedule.isEnabled {
            func append(_ role: AlarmEventRole, _ clock: WallClock, slot: String = "") {
                // Keep the OS key stable across a return. The receipt separately
                // carries the exact acceptance and operation for all callbacks.
                let parts = [owner.root.uuidString, String(owner.store), schedule.id.uuidString, role.rawValue, slot]
                let digest = Array(SHA256.hash(data: Data(parts.joined(separator: ".").utf8)))
                let identifier = UUID(uuid: (
                    digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                    digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]
                ))
                result.append(Entry(
                    owner: owner,
                    scheduleID: schedule.id,
                    role: role,
                    identifier: identifier.uuidString,
                    clock: clock
                ))
            }
            if notificationsAuthorized, preferences[key] != false {
                for plan in SleepReminderPlanner.plans(for: schedule) {
                    let clock = WallClock(
                        weekdays: [plan.weekday],
                        date: nil,
                        hour: plan.hour,
                        minute: plan.minute
                    )
                    append(.bedtimeReminder, clock, slot: plan.identifier)
                }
            }
            guard alarmsAuthorized, !schedule.wakeAudioIsUnavailableOnThisDevice else { continue }
            for plan in WakeAlarmPlanner.plans(for: schedule) {
                if let date = plan.date, date.iso8601String < start.iso8601String ||
                    (date == start && plan.hour * 60 + plan.minute <= minute)
                {
                    continue
                }
                append(plan.role == .gentleAudio ? .gentleWake : .finalWake, WallClock(
                    weekdays: plan.weekdays, date: plan.date, hour: plan.hour, minute: plan.minute
                ))
            }
        }
        return result
    }
}
