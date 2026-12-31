import Foundation
import GRDB
@testable import SleepParalysisCompanion

/// Independent synthetic issuer. Every withdrawal retires the previous permit forever.
/// All signal transitions and coordinator handoffs share one short process-local gate.
/// Only typed state changes run inside it. Never enter a queue or call out under the gate.
final nonisolated class Auth32Authority: @unchecked Sendable {
    fileprivate static let gate = NSLock()
    fileprivate var permit: UUID?

    init(available: Bool = true) {
        permit = available ? UUID() : nil
    }

    func invalidate() {
        Self.gate.withLock { permit = nil }
    }

    func renew() {
        Self.gate.withLock { permit = UUID() }
    }

    var unavailable: Bool {
        Self.gate.withLock { permit == nil }
    }
}

/// Single-use attestation. A grant issued during withdrawal can never become valid.
final nonisolated class Auth32Grant: @unchecked Sendable {
    private let candidates: [Auth32Principal]
    private let authority: Auth32Authority
    private let permit: UUID?
    private var unused = true

    init(verified: [Auth32Principal], authority: Auth32Authority = Auth32Authority()) {
        candidates = verified
        self.authority = authority
        permit = Auth32Authority.gate.withLock { authority.permit }
    }

    fileprivate func consume() throws -> Auth32Principal {
        try Auth32Authority.gate.withLock {
            guard unused else { throw Auth32Error.stale }
            unused = false
            guard candidates.count == 1, let principal = candidates.first else { throw Auth32Error.ownership }
            try confirmLocked()
            return principal
        }
    }

    fileprivate func confirmLocked() throws {
        guard let permit, permit == authority.permit else { throw Auth32Error.stale }
    }
}

/// Inert, bounded test handoff. No arbitrary dispatch or presentation code under admission.
final nonisolated class Auth32Effects: @unchecked Sendable {
    fileprivate var sent = false
    fileprivate var value: String?

    var dispatched: Bool {
        Auth32Authority.gate.withLock { sent }
    }

    var delivered: String? {
        Auth32Authority.gate.withLock { value }
    }
}

/// A capability is meaningful only to the installation coordinator that issued it.
nonisolated struct Auth32Lease: Sendable, Equatable {
    fileprivate let activation: UUID
    fileprivate let coordinator: UUID
}

/// Process-local admission and draining. Registry exclusion covers competing coordinators.
final nonisolated class Auth32LeaseCoordinator: @unchecked Sendable {
    private struct Active {
        let lease: Auth32Lease
        let binding: Auth32Binding
        let grant: Auth32Grant
        let cleanupPermit: UUID
    }

    enum Phase: Sendable, Equatable {
        case beforeOperation, beforeCommit, afterCommitAdmission, afterOperation, retired
        case dispatchRequested, responseReady
    }

    private let hook: @Sendable (Phase) -> Void
    private let cleanup: Auth32Authority
    private let queueKey = DispatchSpecificKey<Bool>()
    private let drain: @Sendable () throws -> Void
    private let identity = UUID()
    private let queue = DispatchQueue(label: "auth32.installation")
    private let lock = Auth32Authority.gate
    private var active: Active?
    private var generation = UUID()
    private var closed = false
    private var maintenancePending = false
    private var registry: Auth32Registry?

    init(
        parent: URL,
        cleanup: Auth32Authority = Auth32Authority(),
        drain: @escaping @Sendable () throws -> Void = {},
        hook: @escaping @Sendable (Phase) -> Void = { _ in }
    ) throws {
        self.cleanup = cleanup
        self.hook = hook
        self.drain = drain
        registry = try Auth32Registry(parent: parent, cleanupPending: { cleanup.unavailable })
        queue.setSpecific(key: queueKey, value: true)
    }

    func activate(_ grant: Auth32Grant) throws -> Auth32Lease {
        try Task.checkCancellation()
        try requireOutsideQueue()
        let (request, permit) = try lock.withLock { () throws -> (UUID, UUID) in
            guard !closed, !maintenancePending else { throw Auth32Error.busy }
            active = nil
            generation = UUID()
            guard let permit = cleanup.permit else { throw Auth32Error.stale }
            return (generation, permit)
        }
        hook(.retired)
        return try serialized {
            guard lock.withLock({ !closed && generation == request }), let registry else {
                throw Auth32Error.stale
            }
            do {
                try drain()
            } catch {
                lock.withLock { closed = true }
                throw Auth32Error.locked
            }
            try Task.checkCancellation()
            let binding = try registry.resolve(grant.consume())

            try Task.checkCancellation()
            return try lock.withLock {
                try grant.confirmLocked()
                guard !closed, generation == request, cleanup.permit == permit else { throw Auth32Error.stale }
                let lease = Auth32Lease(activation: UUID(), coordinator: identity)
                active = Active(lease: lease, binding: binding, grant: grant, cleanupPermit: permit)
                return lease
            }
        }
    }

    func perform(_ action: Auth32Action, lease: Auth32Lease) throws -> String? {
        try Task.checkCancellation()
        return try serialized {
            let binding = try authorized(lease)
            hook(.beforeOperation)
            _ = try authorized(lease)
            try Task.checkCancellation()
            guard let registry else { throw Auth32Error.stale }
            do {
                let result = try registry.perform(
                    action,
                    on: binding,
                    admission: {
                        _ = try self.authorized(lease)
                    },
                    commit: {
                        self.hook(.beforeCommit)
                        try Task.checkCancellation()
                        // Passing this gate admits a transaction to finish under its original root.
                        _ = try self.authorized(lease)
                        self.hook(.afterCommitAdmission)
                    }
                )
                hook(.afterOperation)
                _ = try authorized(lease)
                try Task.checkCancellation()
                return result
            } catch {
                _ = try authorized(lease)
                throw error
            }
        }
    }

    func marker(lease: Auth32Lease, replacing: Data? = nil) throws -> Data {
        try Task.checkCancellation()
        return try serialized {
            let binding = try authorized(lease)
            hook(.beforeOperation)
            _ = try authorized(lease)
            try Task.checkCancellation()
            guard let registry else { throw Auth32Error.stale }
            do {
                let result = try registry.marker(
                    on: binding,
                    replacing: replacing,
                    admission: {
                        _ = try self.authorized(lease)
                    },
                    commit: {
                        self.hook(.beforeCommit)
                        try Task.checkCancellation()
                        _ = try self.authorized(lease)
                        self.hook(.afterCommitAdmission)
                    }
                )
                hook(.afterOperation)
                _ = try authorized(lease)
                try Task.checkCancellation()
                return result
            } catch {
                _ = try authorized(lease)
                throw error
            }
        }
    }

    func dispatch(lease: Auth32Lease, effects: Auth32Effects) throws {
        try Task.checkCancellation()
        hook(.dispatchRequested)
        try serialized {
            try lock.withLock {
                _ = try authorizedLocked(lease)
                effects.sent = true
            }
        }
    }

    /// The asynchronous operation models waiting for an already requested fake response.
    /// Dispatch itself is a separate typed handoff. Never await inside either gate.
    func callback(
        lease: Auth32Lease,
        operation: @Sendable () async throws -> String,
        deliver: Auth32Effects
    ) async throws {
        try Task.checkCancellation()
        _ = try serialized { try authorized(lease) }
        let value: String
        do {
            value = try await operation()
        } catch {
            hook(.responseReady)
            _ = try serialized { try authorized(lease) }
            throw error
        }
        hook(.responseReady)
        try serialized {
            try lock.withLock {
                _ = try authorizedLocked(lease)
                deliver.value = value
            }
        }
    }

    /// Admission closes before waiting for the serialized operation to drain.
    func close() throws {
        try requireOutsideQueue()
        lock.withLock {
            active = nil
            generation = UUID()
            closed = true
        }
        hook(.retired)
        try serialized {
            do {
                try drain()
            } catch {
                throw Auth32Error.locked
            }
            registry = nil
        }
    }

    /// Retire admission before waiting. The issuer must withdraw the active grant first.
    /// The installation lock remains owned by this coordinator throughout maintenance.
    func maintenance(
        grant: Auth32Grant,
        source: UUID,
        _ body: (Auth32Registry, Auth32Principal, () throws -> Void) throws -> Void
    ) throws {
        try Task.checkCancellation()
        try requireOutsideQueue()
        let (request, permit) = try lock.withLock { () throws -> (UUID, UUID) in
            guard !closed, !maintenancePending else { throw Auth32Error.busy }
            if let active, (try? active.grant.confirmLocked()) != nil {
                throw Auth32Error.busy
            }
            guard let permit = cleanup.permit else { throw Auth32Error.stale }
            maintenancePending = true
            active = nil
            generation = UUID()
            return (generation, permit)
        }
        hook(.retired)
        defer { lock.withLock { maintenancePending = false } }
        try serialized {
            guard let registry else { throw Auth32Error.stale }
            do {
                try drain()
            } catch {
                lock.withLock { closed = true }
                throw Auth32Error.locked
            }
            try Task.checkCancellation()
            let principal = try grant.consume()
            let worker = try Auth33Worker(parent: registry.parent, source: source)
            let revalidate = {
                try Task.checkCancellation()
                try worker.validate()
                try registry.verifyParent()
                try self.lock.withLock {
                    try grant.confirmLocked()
                    guard !self.closed, self.maintenancePending, self.generation == request,
                          self.cleanup.permit == permit else { throw Auth32Error.stale }
                }
            }
            try revalidate()
            try body(registry, principal, revalidate)
            try revalidate()
        }
    }

    private func authorized(_ lease: Auth32Lease) throws -> Auth32Binding {
        try lock.withLock { try authorizedLocked(lease) }
    }

    private func authorizedLocked(_ lease: Auth32Lease) throws -> Auth32Binding {
        guard !closed, lease.coordinator == identity, let active, active.lease == lease,
              active.cleanupPermit == cleanup.permit else { throw Auth32Error.stale }
        try active.grant.confirmLocked()
        try Task.checkCancellation()
        return active.binding
    }

    /// Drain and phase probes are synchronous test seams. Reject same-queue reentry
    /// before sync, even when the probe is running inside a registry transaction.
    private func serialized<Value>(_ body: () throws -> Value) throws -> Value {
        try requireOutsideQueue()
        return try queue.sync(execute: body)
    }

    private func requireOutsideQueue() throws {
        guard DispatchQueue.getSpecific(key: queueKey) == nil else { throw Auth32Error.busy }
    }
}

extension Auth32LeaseCoordinator {
    func inspect(_ grant: Auth32Grant) throws -> Auth34Mapping {
        try Task.checkCancellation()
        return try serialized {
            let principal = try grant.consume()
            let (request, permit) = try lock.withLock {
                guard !closed, !maintenancePending, active == nil, let permit = cleanup.permit else {
                    throw Auth32Error.busy
                }
                return (generation, permit)
            }
            guard let registry else { throw Auth32Error.stale }
            return try registry.inspect(principal) {
                try self.lock.withLock {
                    try Task.checkCancellation()
                    try grant.confirmLocked()
                    guard !self.closed, !self.maintenancePending, self.generation == request,
                          self.cleanup.permit == permit, self.active == nil else { throw Auth32Error.stale }
                }
            }
        }
    }

    func retire() throws {
        try requireOutsideQueue()
        try lock.withLock {
            guard !closed, !maintenancePending else { throw Auth32Error.busy }
            active = nil
            generation = UUID()
            maintenancePending = true
        }
        defer { lock.withLock { maintenancePending = false } }
        hook(.retired)
        try serialized {
            do {
                try drain()
            } catch {
                lock.withLock { closed = true }
                throw Auth32Error.locked
            }
        }
    }

    func settingsWorker(lease: Auth32Lease) throws -> Auth33Worker {
        try serialized {
            let binding = try authorized(lease)
            guard let registry, try registry.resolve(binding.principal) == binding else { throw Auth32Error.stale }
            let worker = try Auth33Worker(parent: registry.parent, source: binding.root)
            _ = try authorized(lease)
            return worker
        }
    }

    func commit(_ mapping: Auth34Mapping, lease: Auth32Lease, recovering: Bool = false) throws -> Auth34Snapshot {
        try transition(mapping, lease: lease, operation: recovering ? .reconcile : .fresh)
    }

    @discardableResult
    func confirm(_ mapping: Auth34Mapping, lease: Auth32Lease) throws -> Auth34Snapshot {
        try transition(mapping, lease: lease, operation: .confirm)
    }

    private func transition(
        _ mapping: Auth34Mapping,
        lease: Auth32Lease,
        operation: Auth34Store.Operation
    ) throws -> Auth34Snapshot {
        try serialized {
            func check() throws {
                guard try self.authorized(lease) == mapping.binding else { throw Auth32Error.stale }
            }
            try check()
            guard let registry else { throw Auth32Error.stale }
            hook(.beforeOperation)
            do {
                let result = try registry.transition(mapping, operation: operation, check: check) {
                    self.hook(.beforeCommit)
                    try check()
                    self.hook(.afterCommitAdmission)
                }
                hook(.afterOperation)
                try check()
                return result
            } catch {
                try check()
                throw error
            }
        }
    }
}

extension Auth32LeaseCoordinator {
    /// Runs one synchronous synthetic retirement step under the installation lock.
    /// Admission is withdrawn before the drain and no external callback runs inside.
    func retirementMaintenance(
        grant: Auth32Grant,
        _ body: (Auth32Registry, Auth32Principal, () throws -> Void) throws -> Void
    ) throws {
        try Task.checkCancellation()
        try requireOutsideQueue()
        let (request, permit) = try lock.withLock { () throws -> (UUID, UUID) in
            guard !closed, !maintenancePending else { throw Auth32Error.busy }
            if let active, (try? active.grant.confirmLocked()) != nil {
                throw Auth32Error.busy
            }
            guard let permit = cleanup.permit else { throw Auth32Error.stale }
            maintenancePending = true
            active = nil
            generation = UUID()
            return (generation, permit)
        }
        defer { lock.withLock { maintenancePending = false } }
        try serialized {
            guard let registry else { throw Auth32Error.stale }
            do { try drain() } catch {
                lock.withLock { closed = true }
                throw Auth32Error.locked
            }
            let principal = try grant.consume()
            let check = {
                try Task.checkCancellation()
                try registry.verifyParent()
                try self.lock.withLock {
                    try grant.confirmLocked()
                    guard !self.closed, self.maintenancePending, self.generation == request,
                          self.cleanup.permit == permit else { throw Auth32Error.stale }
                }
            }
            try check()
            try body(registry, principal, check)
            try check()
        }
    }
}

extension Auth32LeaseCoordinator {
    func retirementSnapshot(_ lease: Auth32Lease) throws -> Auth32Snapshot {
        try serialized {
            let binding = try authorized(lease)
            guard let registry else { throw Auth32Error.stale }
            let snapshot = try registry.maintenanceSnapshot()
            guard snapshot.entries.contains(binding) else { throw Auth32Error.ownership }
            for entry in snapshot.entries {
                guard try registry.resolve(entry.principal) == entry else { throw Auth32Error.stale }
            }
            _ = try authorized(lease)
            // Neither owner can retire a sealed mapping, its recovery copies or downgrade fence.
            // Reject the whole installation before the caller seals the presentation.
            guard snapshot.version == 1 else { throw Auth32Error.migration }
            return snapshot
        }
    }
}

extension Auth32LeaseCoordinator {
    nonisolated struct ShellSnapshot: Sendable {
        let profile: LocalProfile
        let history: [SubmittedCheckIn]
        let clips: [PersonalAudioClipMetadata]
        let media: [UUID: Data]
    }

    /// Read one consistent shell projection without creating a store or running migrations.
    func shellSnapshot(_ lease: Auth32Lease) throws -> ShellSnapshot {
        try serialized {
            let binding = try authorized(lease)
            guard let registry else { throw Auth32Error.stale }
            let root = registry.parent.appendingPathComponent(binding.root.uuidString)
            func check() throws {
                try registry.verifyParent()
                _ = try Auth34Store.walMode(root, binding: binding)
                guard try registry.resolve(binding.principal) == binding else { throw Auth32Error.stale }
                guard try self.authorized(lease) == binding else { throw Auth32Error.stale }
            }
            try check()
            var config = Configuration()
            config.readonly = true
            let reader = try DatabaseQueue(path: root.appendingPathComponent("store").path, configuration: config)
            do {
                let result = try reader.read { database in
                    let key = binding.profile.uuidString
                    guard let profile = try LocalProfileRecord.fetchOne(database, key: key)?.domainValue(),
                          profile.id == binding.profile, profile.accountUserID == binding.principal.subject,
                          profile.ownership == .accountLinked, profile.accountLinkState == .linked
                    else { throw Auth32Error.ownership }
                    let history = try SubmittedCheckInRecord
                        .filter(Column("profileID") == key && Column("deletedAt") == nil)
                        .order(Column("reportedForLocalDate").desc, Column("id"))
                        .fetchAll(database)
                        .map { try $0.domainValue() }
                    let clips = try PersonalAudioClipMetadataRecord
                        .filter(Column("profileID") == key)
                        .order(Column("createdOrImportedAt"), Column("id"))
                        .fetchAll(database)
                        .map { try $0.domainValue() }
                    var media: [UUID: Data] = [:]
                    for clip in clips where clip.availability == .ready {
                        let file = root.appendingPathComponent(clip.id.uuidString)
                        let identity = try Auth32Identity(file)
                        try Auth32Files.check(file, as: Auth32Files.owner)
                        media[clip.id] = try Auth32Files.contents(file)
                        guard try Auth32Identity(file) == identity else { throw Auth32Error.stale }
                    }
                    return ShellSnapshot(profile: profile, history: history, clips: clips, media: media)
                }
                try reader.close()
                try check()
                return result
            } catch {
                try? reader.close()
                try check()
                throw error
            }
        }
    }
}
