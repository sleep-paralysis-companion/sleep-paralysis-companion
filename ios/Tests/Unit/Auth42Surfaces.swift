import Foundation
@testable import SleepParalysisCompanion

@MainActor
final class Auth42Surfaces {
    enum Kind { case widget, deepLink, manualIntent, activity }
    enum Failure: Error { case residualActivity }
    struct Handle: Equatable {
        fileprivate let id: UUID
        let owner: Auth42Owner
        fileprivate let session: UUID?
        fileprivate let kind: Kind
        fileprivate let action: SleepSessionAudioAction
        fileprivate let expiresAt: Date
    }

    struct Counts {
        var starts = 0
        var updates = 0
        var stops = 0
        var endRetries = 0
        var deliveryAttempts = 0
        var enqueueAttempts = 0
        var captured = 0
        var enqueued = 0
        var delivered = 0
        var rejected = 0
        var withdrawals = 0
        var endAttempts = 0
        var endCompletions = 0
    }

    private var current: Auth42Owner?
    private var sealed = Set<Auth42Owner>()
    private var retired = Set<Auth42Owner>()
    private var session: UUID?
    private var state = InstallationSleepState(startedAt: nil, presented: false, status: .ready)
    private struct Request: Hashable {
        let owner: Auth42Owner
        let id: UUID
    }

    private var pending: [Request: Handle] = [:]
    private var submitted = Set<Request>()
    private(set) var activities: [Auth42Owner: UUID] = [:]
    private(set) var timestamps: [Auth42Owner: Date] = [:]

    func seedForeignActivity(_ owner: Auth42Owner, date: Date) {
        guard current != owner else { return }
        activities[owner] = UUID()
        timestamps[owner] = date
    }

    private(set) var counts = Counts()
    var failNextEnd = false
    var activityActive: Bool {
        current.flatMap { activities[$0] } != nil
    }

    private(set) var idleTimerDisabled = false

    func activate(_ owner: Auth42Owner) {
        guard current == nil, !sealed.contains(owner), !retired.contains(owner) else { return }
        current = owner
    }

    func seal(_ owner: Auth42Owner) {
        sealed.insert(owner)
    }

    func retire(_ owner: Auth42Owner) throws {
        if retired.contains(owner) {
            return
        }
        guard current == owner, sealed.contains(owner) else { throw Failure.residualActivity }
        let removed = pending.values.filter { $0.owner == owner }.count
        pending = pending.filter { $0.value.owner != owner }
        counts.withdrawals += removed
        try finish(owner)
        retired.insert(owner)
        current = nil
    }

    private func finish(_ owner: Auth42Owner) throws {
        if state.startedAt != nil {
            counts.stops += 1
        }
        state = InstallationSleepState(startedAt: nil, presented: false, status: .ready)
        timestamps[owner] = nil
        idleTimerDisabled = false
        guard let session else { return }
        guard activities[owner] == session else { throw Failure.residualActivity }
        if counts.endAttempts > counts.endCompletions {
            counts.endRetries += 1
        }
        counts.endAttempts += 1
        if failNextEnd {
            failNextEnd = false
            throw Failure.residualActivity
        }
        activities[owner] = nil
        guard activities[owner] == nil else { throw Failure.residualActivity }
        self.session = nil
        counts.endCompletions += 1
    }

    func apply(_ command: InstallationSleepCommand, owner: Auth42Owner) -> InstallationSleepState? {
        guard valid(owner) else { counts.rejected += 1; return nil }
        switch command {
        case let .start(date, audio):
            guard start(owner, date: date, audio: audio) else { return nil }
        case .minimize:
            guard state.startedAt != nil else { counts.rejected += 1; return nil }
            state = InstallationSleepState(startedAt: state.startedAt, presented: false, status: state.status)
            idleTimerDisabled = false
        case .present:
            guard state.startedAt != nil else { counts.rejected += 1; return nil }
            state = InstallationSleepState(startedAt: state.startedAt, presented: true, status: state.status)
            idleTimerDisabled = true
        case .end:
            do {
                try finish(owner)
            } catch {
                counts.rejected += 1
            }
        case let .audio(action, present):
            return update(action, present: present)
        }
        return state
    }

    private func start(_ owner: Auth42Owner, date: Date, audio: Bool) -> Bool {
        if state.startedAt == nil {
            guard session == nil, activities[owner] == nil else { return false }
            session = UUID()
            activities[owner] = session
            timestamps[owner] = date
            counts.starts += 1
        }
        state = InstallationSleepState(
            startedAt: state.startedAt ?? date,
            presented: true,
            status: audio ? .playing : state.status
        )
        idleTimerDisabled = true
        return true
    }

    private func update(_ action: SleepSessionAudioAction, present: Bool) -> InstallationSleepState? {
        guard state.startedAt != nil else { counts.rejected += 1; return nil }
        counts.updates += 1
        let status: SleepSessionAudioStatus = switch action {
        case .pause: state.status == .playing ? .paused : state.status
        case .resume, .startOrResume: .playing
        }
        state = InstallationSleepState(
            startedAt: state.startedAt,
            presented: present || state.presented,
            status: status
        )
        if present {
            idleTimerDisabled = true
        }
        return state
    }

    func capture(
        id: UUID = UUID(),
        owner: Auth42Owner,
        kind: Kind,
        action: SleepSessionAudioAction,
        expiresAt: Date
    ) -> Handle? {
        guard valid(owner), state.startedAt != nil || (kind == .widget && action == .startOrResume)
        else { counts.rejected += 1; return nil }
        counts.captured += 1
        return Handle(id: id, owner: owner, session: session, kind: kind, action: action, expiresAt: expiresAt)
    }

    func enqueue(_ handle: Handle) -> Bool {
        counts.enqueueAttempts += 1
        let key = Request(owner: handle.owner, id: handle.id)
        guard valid(handle.owner), session == handle.session, !submitted.contains(key) else {
            counts.rejected += 1
            return false
        }
        pending[key] = handle
        submitted.insert(key)
        counts.enqueued += 1
        return true
    }

    func deliver(_ handle: Handle, now: Date) -> InstallationSleepState? {
        counts.deliveryAttempts += 1
        let key = Request(owner: handle.owner, id: handle.id)
        guard pending[key] == handle, valid(handle.owner) else { counts.rejected += 1; return nil }
        pending[key] = nil
        guard session == handle.session, now < handle.expiresAt else { counts.rejected += 1; return nil }
        let command: InstallationSleepCommand = if handle.kind == .deepLink {
            .present
        } else if handle.session == nil {
            .start(now, true)
        } else {
            .audio(handle.action, handle.kind != .activity)
        }
        guard let result = apply(command, owner: handle.owner) else { return nil }
        counts.delivered += 1
        return result
    }

    private func valid(_ owner: Auth42Owner) -> Bool {
        current == owner && !sealed.contains(owner) && !retired.contains(owner)
    }
}
