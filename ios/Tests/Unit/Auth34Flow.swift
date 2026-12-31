import Foundation
import Supabase

nonisolated struct Auth34Ticket: Sendable {
    let session: Session
    let generation: UUID
    let lease: Auth32Lease
    let principal: Auth32Principal
    let coordinator: Auth32LeaseCoordinator
}

nonisolated enum Auth34Evidence: Equatable {
    case existing(Auth32Principal), confirmedNew, unknown, partial, offline, empty, timeout, conflict
    case deleted, denied, unsupported, guest, formerOwner, converting, stale
}

nonisolated enum Auth34Phase: Equatable {
    case signedOut, provider, review, eligible, reserved, sdkStored, identityStored, accepted
    case leased, activated, committed, published, blocked, closing
}

nonisolated enum Auth34Exit: CaseIterable {
    case back, cancel, chooseAgain, background
}

/// One synchronous event per turn. The provider and worker return across suspension
/// boundaries with an attempt or ticket. No actor hop between final checks and publication.
@MainActor
final class Auth34Flow {
    private let vault: Auth34Vault
    private let coordinator: Auth32LeaseCoordinator
    private let authority = Auth32Authority(available: false)
    private var canRecheck = true
    private var closure: UUID?
    private var terminalPending = false
    private var closingIntent: Auth34Intent?
    private var sourceProject: UUID?
    private var expected: Auth34Identity?
    private var provider: Auth34Provider?
    private var storage: Auth34SDKStorage?
    private var candidate: Session?
    private var proposed: Auth34Intent?
    var presentedIntent: Auth34Intent? {
        phase == .published ? proposed : nil
    }

    private var lease: Auth32Lease?
    private var prepared: Auth34Snapshot?
    private var recovering = false
    private var retired = false
    private(set) var phase = Auth34Phase.blocked
    private(set) var attempt: UUID?
    private(set) var visible: Auth34Snapshot?
    private(set) var worker: Auth34Ticket?
    private(set) var publications = 0
    private(set) var admissions = 0
    private(set) var activations = 0
    var replayInFlight: Auth34Ticket?

    init(parent: URL, vault: Auth34Vault) throws {
        self.vault = vault
        coordinator = try Auth32LeaseCoordinator(parent: parent)
        try? recheckClosed()
    }

    func recheckClosed() throws {
        guard phase == .blocked, canRecheck, !retired, authority.unavailable, attempt == nil,
              lease == nil, worker == nil, replayInFlight == nil else { throw Auth34Failure.busy }
        let receipt = try vault.closed()
        guard closure == nil || closure == receipt else { throw Auth34Failure.conflict }
        closure = receipt
        phase = .signedOut
    }

    func verifyChooser() throws {
        guard phase == .signedOut, !retired, try vault.closed() == closure else { throw Auth34Failure.denied }
    }

    func begin(_ provider: Auth34Provider) throws -> (UUID, Auth34SDKStorage) {
        guard phase == .signedOut, !retired else { throw Auth34Failure.busy }
        phase = .blocked
        guard try vault.closed() == closure else { throw Auth34Failure.conflict }
        let id = UUID()
        let sandbox = Auth34SDKStorage(attempt: id)
        authority.renew()
        attempt = id
        storage = sandbox
        self.provider = provider
        phase = .provider
        return (id, sandbox)
    }

    func returned(_ id: UUID, project: UUID, session: Session?) throws {
        guard id == attempt, phase == .provider else { throw Auth34Failure.conflict }
        guard let session else {
            exit(.cancel, id: id)
            return
        }
        sourceProject = project
        candidate = session
        phase = .review
    }

    func exit(_ reason: Auth34Exit, id: UUID) {
        guard id == attempt, phase != .published, phase != .closing else { return }
        if reason == .background, phase == .provider {
            return
        }
        if phase == .committed, let intent = proposed {
            // Cancellation before presentation must require an explicit recovery event.
            try? vault.replace(.active(intent), with: .suspended(intent))
        }
        seal()
        try? recheckClosed()
    }

    func inspect(_ id: UUID, evidence: Auth34Evidence) throws {
        guard id == attempt, phase == .review else { throw Auth34Failure.busy }
        do {
            try Task.checkCancellation()
            guard case let .existing(owner) = evidence, let candidate, let provider,
                  owner.subject == candidate.user.id, owner.project == sourceProject,
                  let closure, try vault.closed() == closure
            else { throw Auth34Failure.denied }
            let mapping = try coordinator.inspect(grant(owner))
            guard mapping.prior >= 0, mapping.prior < .max,
                  mapping.binding.principal == owner else { throw Auth34Failure.conflict }
            proposed = Auth34Intent(
                operation: UUID(),
                attempt: id,
                stamp: Auth34Stamp(principal: owner, provider: provider, generation: UUID()),
                mapping: mapping,
                priorClosure: closure
            )
            phase = .eligible
        } catch {
            exit(.cancel, id: id)
            throw error
        }
    }

    func consent(_ id: UUID) throws {
        guard id == attempt, phase == .eligible, let intent = proposed, let candidate, let storage
        else { throw Auth34Failure.busy }
        do {
            try Task.checkCancellation()
            guard try vault.closed() == intent.priorClosure,
                  try coordinator.inspect(grant(intent.stamp.principal)) == intent.mapping
            else {
                throw Auth34Failure.conflict
            }
            self.candidate = try storage.consume(attempt: id, expected: candidate)
            self.storage = nil
            try vault.replace(.closed(intent.priorClosure), with: .reserved(intent))
            canRecheck = false
            phase = .reserved
        } catch {
            seal()
            try? recheckClosed()
            throw error
        }
    }

    private func grant(_ owner: Auth32Principal) -> Auth32Grant {
        Auth32Grant(verified: [owner], authority: authority)
    }

    /// Explicitly step over one durability boundary. Old callbacks cannot advance a replacement.
    func advance(_ id: UUID) throws {
        guard id == attempt, let intent = proposed, phase != .published, phase != .closing,
              phase != .eligible else { throw Auth34Failure.busy }
        do {
            try Task.checkCancellation()
            switch phase {
            case .reserved, .sdkStored, .identityStored:
                try promote(intent)
            case .accepted, .leased, .activated, .committed:
                try activate(intent)
            default: throw Auth34Failure.busy
            }
        } catch {
            seal()
            throw error
        }
    }

    private func promote(_ intent: Auth34Intent) throws {
        guard try vault.record() == .reserved(intent), let candidate else { throw Auth34Failure.conflict }
        let pair = Auth34Pair(stamp: intent.stamp, session: candidate)
        switch phase {
        case .reserved:
            try vault.slots.installSDK(pair)
            phase = .sdkStored
        case .sdkStored:
            try vault.slots.accept(pair)
            phase = .identityStored
        default:
            guard try vault.slots.verified(intent.stamp) == candidate else { throw Auth34Failure.conflict }
            try vault.replace(.reserved(intent), with: .accepted(intent))
            expected = try Auth34Identity(intent.stamp, session: candidate, now: vault.slots.now)
            self.candidate = nil
            phase = .accepted
        }
    }

    private func activate(_ intent: Auth34Intent) throws {
        let record = try vault.record()
        guard record == .accepted(intent) || record == .active(intent) else { throw Auth34Failure.conflict }
        let session = try vault.slots.verified(intent.stamp)
        guard try Auth34Identity(intent.stamp, session: session, now: vault.slots.now) == expected
        else { throw Auth34Failure.conflict }
        if phase == .accepted {
            let observed = try coordinator.inspect(grant(intent.stamp.principal))
            let same = observed == intent.mapping
            let applied = observed.prior == intent.mapping.prior + 1
            guard observed.binding == intent.mapping.binding,
                  (same && record == .accepted(intent)) || (applied && recovering)
            else { throw Auth34Failure.conflict }
            lease = try coordinator.activate(grant(intent.stamp.principal))
            phase = .leased
            return
        }
        guard let lease else { throw Auth34Failure.missing }
        if phase == .leased {
            prepared = try coordinator.commit(intent.mapping, lease: lease, recovering: recovering)
            activations += 1
            phase = .activated
            return
        }
        guard try coordinator.confirm(intent.mapping, lease: lease) == prepared else { throw Auth34Failure.conflict }
        if phase == .activated {
            if record == .accepted(intent) {
                try vault.replace(record, with: .active(intent))
            }
            phase = .committed
            return
        }
        guard record == .active(intent), let prepared, prepared.binding == intent.mapping.binding,
              prepared.receipt == intent.mapping.prior + 1, attempt != nil, !authority.unavailable,
              try vault.slots.verified(intent.stamp) == session else { throw Auth34Failure.conflict }
        try Task.checkCancellation()
        visible = prepared
        publications += 1
        phase = .published
        worker = Auth34Ticket(
            session: session,
            generation: intent.stamp.generation,
            lease: lease,
            principal: intent.stamp.principal,
            coordinator: coordinator
        )
        admissions += 1
        // Only a completed, serialized handoff can leave a cold-launch receipt.
        // On an uncertain write, withdraw both capabilities. A dropped marker
        // requires deliberate recovery. A surviving marker proves prior publication.
        try vault.replace(.active(intent), with: .presented(intent))
    }

    func isCurrent(_ ticket: Auth34Ticket) -> Bool {
        guard phase == .published, let intent = proposed, worker?.lease == ticket.lease,
              ticket.generation == intent.stamp.generation, ticket.principal == intent.stamp.principal,
              ticket.coordinator === coordinator, worker?.session == ticket.session else { return false }
        do {
            guard try vault.record() == .presented(intent), try vault.slots.verified(intent.stamp) == ticket.session
            else { throw Auth34Failure.conflict }
            try coordinator.confirm(intent.mapping, lease: ticket.lease)
            return true
        } catch {
            seal()
            return false
        }
    }

    func exportSnapshot(_ ticket: Auth34Ticket) throws -> Auth34Snapshot {
        guard isCurrent(ticket), let intent = proposed else { throw Auth34Failure.denied }
        return try coordinator.confirm(intent.mapping, lease: ticket.lease)
    }

    private func seal() {
        authority.invalidate()
        storage?.revoke()
        storage = nil
        candidate = nil
        provider = nil
        sourceProject = nil
        expected = nil
        proposed = nil
        attempt = nil
        visible = nil
        worker = nil
        replayInFlight = nil
        prepared = nil
        lease = nil
        recovering = false
        phase = .blocked
    }

    func shutdown() throws {
        seal()
        retired = true
        try coordinator.close()
    }
}

extension Auth34Flow {
    /// A cold launch is observation only until a completed presentation is verified.
    /// Earlier transitions need an explicit matching recovery event.
    func recover(matching owner: Auth32Principal? = nil) throws -> UUID {
        guard phase == .blocked, !retired else { throw Auth34Failure.busy }
        try Task.checkCancellation()
        let record = try vault.record()
        let intent: Auth34Intent
        switch record {
        case let .presented(value): intent = value
        case let .active(value), let .accepted(value), let .reserved(value), let .suspended(value):
            guard owner != nil else { throw Auth34Failure.denied }
            intent = value
        default: throw Auth34Failure.denied
        }
        guard owner == nil || owner == intent.stamp.principal,
              intent.mapping.binding.principal == intent.stamp.principal,
              intent.mapping.prior >= 0, intent.mapping.prior < .max else { throw Auth34Failure.conflict }
        canRecheck = false
        let verified = try vault.slots.verified(intent.stamp)
        try coordinator.retire()
        authority.renew()
        let observed = try coordinator.inspect(grant(intent.stamp.principal))
        guard observed.binding == intent.mapping.binding else { throw Auth34Failure.conflict }
        try reconcile(record, intent: intent, observed: observed)
        let fresh = UUID()
        attempt = fresh
        proposed = intent
        expected = try Auth34Identity(intent.stamp, session: verified, now: vault.slots.now)
        recovering = true
        phase = .accepted
        return fresh
    }

    private func reconcile(_ record: Auth34Record, intent: Auth34Intent, observed: Auth34Mapping) throws {
        if record == .reserved(intent) {
            guard observed == intent.mapping else { throw Auth34Failure.conflict }
            try vault.replace(record, with: .accepted(intent))
        }
        // Consume the cold-launch proof before giving this scene an attempt.
        // Even if its later suspension write is lost, a second launch stays sealed.
        if record == .suspended(intent) || record == .presented(intent) {
            guard observed.prior == intent.mapping.prior + 1 else { throw Auth34Failure.conflict }
            try vault.replace(record, with: .active(intent))
        }
    }

    func startClosing() throws {
        guard phase == .published, let intent = proposed else { throw Auth34Failure.busy }
        do {
            _ = try vault.slots.matching(intent.stamp)
        } catch {
            seal()
            throw error
        }
        try start(intent, scope: .logout)
    }

    /// Synthetic explicit confirmation event. Provider selection never enters this path.
    func startRemoval(_ ticket: Auth34Ticket, request: UUID, remote: Bool) throws {
        guard isCurrent(ticket), let intent = proposed else { throw Auth34Failure.denied }
        let scope: Auth35Scope = remote ? .remote(request) : .local(request)
        let snapshot = try coordinator.retirementSnapshot(ticket.lease)
        _ = try Auth35Plan(intent, scope: scope, journal: vault.journal, snapshot: snapshot)
        try start(intent, scope: scope, snapshot: snapshot)
    }

    private func start(_ intent: Auth34Intent, scope: Auth35Scope, snapshot: Auth32Snapshot? = nil) throws {
        seal()
        try vault.start(.presented(intent), intent: intent, scope: scope, snapshot: snapshot)
        closingIntent = intent
        try coordinator.retire()
        phase = .closing
    }

    /// Local retirement never authorizes a snapshot or a worker. Only a matching
    /// expired pair can enter this path. Partial reservations have their own drain.
    func signOutExpired(matching owner: Auth32Principal) throws {
        guard !retired, phase == .published || phase == .blocked else { throw Auth34Failure.busy }
        let record = try vault.record()
        let intent: Auth34Intent
        switch record {
        case let .presented(value), let .accepted(value), let .active(value), let .suspended(value):
            intent = value
        default: throw Auth34Failure.denied
        }
        guard intent.stamp.principal == owner, intent.mapping.binding.principal == owner,
              phase != .published || proposed == intent else { throw Auth34Failure.conflict }
        let pair = try vault.slots.matching(intent.stamp)
        guard pair.expiresAt <= vault.slots.now else { throw Auth34Failure.denied }
        seal()
        canRecheck = false
        try coordinator.retire()
        try vault.start(record, intent: intent, scope: .logout)
        closingIntent = intent
        phase = .closing
    }

    /// Explicit, owner-bound abandonment is safe only before activation with
    /// the same untouched mapping. No recovery grants access to a single slot.
    func abandonReservation(matching owner: Auth32Principal) throws {
        guard phase == .blocked, !retired, case let .reserved(intent) = try vault.record(),
              intent.stamp.principal == owner else { throw Auth34Failure.denied }
        try coordinator.retire()
        authority.renew()
        guard try coordinator.inspect(grant(owner)) == intent.mapping else { throw Auth34Failure.conflict }
        authority.invalidate()
        try vault.start(.reserved(intent), intent: intent, scope: .abandonment)
        closingIntent = intent
        canRecheck = false
        phase = .closing
    }

    func resumeClosing() throws {
        guard phase == .blocked, !retired, case let .closing(intent, _) = try vault.record(),
              intent.mapping.binding.principal == intent.stamp.principal else { throw Auth34Failure.denied }
        closingIntent = intent
        canRecheck = false
        try coordinator.retire()
        phase = .closing
    }

    /// Delayed callers must return the captured operation. Only the synchronous
    /// driver may select the current operation without crossing a suspension.
    func closeStep(matching operation: UUID) throws {
        guard closingIntent?.operation == operation else { throw Auth34Failure.conflict }
        try closeStep()
    }

    func closeStep() throws {
        try Task.checkCancellation()
        guard phase == .closing, !retired, let intent = closingIntent, authority.unavailable,
              lease == nil, worker == nil, replayInFlight == nil, attempt == nil else { throw Auth34Failure.busy }
        let record = try vault.record()
        if terminalPending, record == .closed(intent.operation) {
            try finishClosing(intent)
            return
        }
        guard case let .closing(original, done) = record, original == intent else { throw Auth34Failure.denied }
        guard let plan = vault.journal.plan, plan.intent == intent else { throw Auth34Failure.missing }
        try plan.check(vault, done: done)
        let previous = Auth34Record.closing(intent, done)
        if let next = Auth34Effect.allCases.first(where: { !done.contains($0) }) {
            try plan.perform(next, done: done, vault: vault, coordinator: coordinator)
            try vault.replace(previous, with: .closing(intent, done.union([next])))
        } else if try vault.slots.readSDK() != nil {
            try vault.slots.retireSDK(intent.stamp)
        } else if try vault.slots.readIdentity() != nil || vault.slots.readPin() != nil {
            try vault.slots.retireIdentity(intent.stamp)
        } else {
            try vault.slots.requireEmpty()
            terminalPending = true
            try vault.replace(previous, with: .closed(intent.operation))
            try finishClosing(intent)
        }
    }

    private func finishClosing(_ intent: Auth34Intent) throws {
        guard terminalPending, try vault.closed() == intent.operation else { throw Auth34Failure.conflict }
        terminalPending = false
        closingIntent = nil
        closure = intent.operation
        canRecheck = true
        phase = .signedOut
    }

    func close() throws {
        try startClosing()
        while phase == .closing {
            try closeStep()
        }
    }
}
