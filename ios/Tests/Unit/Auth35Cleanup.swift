import Foundation

@MainActor
protocol Auth35Drain: AnyObject {
    func drain(_ intent: Auth34Intent) throws
}

@MainActor
protocol Auth35Removal: AnyObject {
    func remove(
        _ intent: Auth34Intent,
        request: UUID,
        snapshot: Auth32Snapshot,
        coordinator: Auth32LeaseCoordinator
    ) throws
}

nonisolated struct Auth35Receipt: Equatable {
    let request: UUID
    let intent: Auth34Intent
}

nonisolated enum Auth35Scope: Equatable {
    case logout, abandonment, local(UUID), remote(UUID)

    var request: UUID? {
        switch self {
        case .logout, .abandonment: nil
        case let .local(id), let .remote(id): id
        }
    }
}

/// Protected synthetic installation state. The adapters are retained capabilities,
/// separate from the non-secret operation metadata. Never infer a missing adapter.
@MainActor
final class Auth35Plan {
    let intent: Auth34Intent
    let scope: Auth35Scope
    let exports: (any Auth35Drain)?
    let removal: (any Auth35Removal)?
    let snapshot: Auth32Snapshot?
    let inventory = Auth34Effect.allCases

    init(
        _ intent: Auth34Intent,
        scope: Auth35Scope,
        journal: any Auth34Journal,
        snapshot: Auth32Snapshot?
    ) throws {
        self.snapshot = snapshot
        self.intent = intent
        self.scope = scope
        exports = journal.exportDrain
        removal = journal.removal
        try validate(journal)
    }

    func validate(_ journal: any Auth34Journal) throws {
        guard intent.mapping.binding.principal == intent.stamp.principal,
              exports === journal.exportDrain else { throw Auth34Failure.conflict }
        if let request = scope.request {
            guard removal != nil, removal === journal.removal,
                  snapshot?.entries.contains(intent.mapping.binding) == true else { throw Auth34Failure.denied }
            if scope == .remote(request) {
                guard journal.remoteReceipt == Auth35Receipt(request: request, intent: intent)
                else { throw Auth34Failure.denied }
            }
        }
    }

    func check(_ vault: Auth34Vault, done: Set<Auth34Effect>) throws {
        try validate(vault.journal)
        guard vault.journal.plan === self, try vault.record() == .closing(intent, done),
              Set(inventory.prefix(done.count)) == done,
              done.allSatisfy({ vault.journal.confirmed($0, operation: intent.operation) })
        else { throw Auth34Failure.conflict }
        if done.count < inventory.count, scope != .abandonment {
            _ = try vault.slots.matching(intent.stamp)
        }
    }

    func perform(
        _ next: Auth34Effect,
        done: Set<Auth34Effect>,
        vault: Auth34Vault,
        coordinator: Auth32LeaseCoordinator
    ) throws {
        try check(vault, done: done)
        if vault.journal.confirmed(next, operation: intent.operation) {
            return
        }
        do {
            if next == .exports {
                try exports?.drain(intent)
            }
            if next == .cleanup, let request = scope.request, let removal, let snapshot {
                try removal.remove(intent, request: request, snapshot: snapshot, coordinator: coordinator)
            }
            try check(vault, done: done)
            try vault.journal.confirm(next, operation: intent.operation)
        } catch {
            try check(vault, done: done)
            throw error
        }
        try check(vault, done: done)
        guard vault.journal.confirmed(next, operation: intent.operation) else { throw Auth34Failure.conflict }
    }
}

extension Auth34Vault {
    func start(
        _ record: Auth34Record,
        intent: Auth34Intent,
        scope: Auth35Scope,
        snapshot: Auth32Snapshot? = nil
    ) throws {
        let plan = try Auth35Plan(intent, scope: scope, journal: journal, snapshot: snapshot)
        guard try self.record() == record else { throw Auth34Failure.conflict }
        try journal.start(plan)
        guard journal.plan === plan, try self.record() == .closing(intent, []) else { throw Auth34Failure.conflict }
    }
}
