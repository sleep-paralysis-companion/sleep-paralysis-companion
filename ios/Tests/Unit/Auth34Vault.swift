import Foundation

nonisolated struct Auth34Intent: Equatable {
    let operation: UUID
    let attempt: UUID
    let stamp: Auth34Stamp
    let mapping: Auth34Mapping
    let priorClosure: UUID
}

nonisolated enum Auth34Effect: CaseIterable {
    case withdraw, queuedWork, saves, exports, cleanup
}

nonisolated enum Auth34Record: Equatable {
    case closed(UUID)
    case reserved(Auth34Intent)
    case accepted(Auth34Intent)
    case active(Auth34Intent)
    case presented(Auth34Intent)
    case suspended(Auth34Intent)
    case closing(Auth34Intent, Set<Auth34Effect>)
}

@MainActor
protocol Auth34Journal: AnyObject {
    var exportDrain: (any Auth35Drain)? { get }
    var removal: (any Auth35Removal)? { get }
    var remoteReceipt: Auth35Receipt? { get }
    var plan: Auth35Plan? { get }
    var lastClosure: UUID { get }
    func start(_ plan: Auth35Plan) throws
    func confirmed(_ effect: Auth34Effect, operation: UUID) -> Bool
    func read() throws -> Auth34Record
    func write(_ record: Auth34Record) throws
    func confirm(_ effect: Auth34Effect, operation: UUID) throws
}

/// The protected journal and each protected credential slot are separate durability domains.
/// Only this installation's MainActor transition owner performs compare-and-replace.
@MainActor
final class Auth34Vault {
    let slots: any Auth34Slots
    let journal: any Auth34Journal

    init(slots: any Auth34Slots, journal: any Auth34Journal) {
        self.slots = slots
        self.journal = journal
    }

    func record() throws -> Auth34Record {
        try slots.checkProtection()
        return try journal.read()
    }

    func replace(_ expected: Auth34Record, with next: Auth34Record) throws {
        guard try record() == expected else { throw Auth34Failure.conflict }
        try journal.write(next)
        guard try record() == next else { throw Auth34Failure.conflict }
    }

    func closed() throws -> UUID {
        guard case let .closed(receipt) = try record(), receipt == journal.lastClosure,
              journal.plan == nil else { throw Auth34Failure.denied }
        try slots.requireEmpty()
        return receipt
    }
}
