import Foundation
import Supabase
import XCTest

@MainActor
final class Auth34JournalFixture: Auth34Journal {
    let deviceEffects = Auth42Effects()
    private(set) var lastClosure = UUID()
    lazy var durable: Auth34Record? = .closed(lastClosure)
    var exportDrain: (any Auth35Drain)?
    var removal: (any Auth35Removal)?
    var remoteReceipt: Auth35Receipt?
    private(set) var plan: Auth35Plan?
    private var requests = Set<UUID>()
    private var outgoing = Set<ExternalID>()
    private(set) var calls: [UUID: [Auth34Effect: Int]] = [:]
    private(set) var completions: [UUID: [Auth34Effect: Int]] = [:]

    func start(_ plan: Auth35Plan) throws {
        if let request = plan.scope.request, requests.contains(request) {
            throw Auth34Failure.conflict
        }
        if !dropWrite {
            deviceEffects.seal(plan.intent)
            self.plan = plan
            let binding = plan.intent.mapping.binding
            outgoing = external.filter { $0.root == binding.root && $0.generation == binding.generation }
            if let request = plan.scope.request {
                requests.insert(request)
            }
        }
        try write(.closing(plan.intent, []))
    }

    func confirmed(_ effect: Auth34Effect, operation: UUID) -> Bool {
        completions[operation]?[effect] == 1
    }

    enum ExternalKind { case alarm, reminder, playback, activity }

    struct ExternalID: Hashable {
        let root: UUID
        let generation: UInt64
        let localID: UUID
        let kind: ExternalKind
    }

    var external = Set<ExternalID>()
    var failed: Auth34Effect?
    var lost: Auth34Effect?
    var dropWrite = false
    var loseReply = false
    private(set) var completed: [UUID: Set<Auth34Effect>] = [:]

    func read() throws -> Auth34Record {
        guard let durable else { throw Auth34Failure.missing }
        return durable
    }

    func write(_ record: Auth34Record) throws {
        if !dropWrite {
            if case let .closed(receipt) = record {
                lastClosure = receipt
                plan = nil
            }
            durable = record
        }
        if loseReply {
            throw Auth34Failure.interrupted
        }
    }

    func confirm(_ effect: Auth34Effect, operation: UUID) throws {
        calls[operation, default: [:]][effect, default: 0] += 1
        if failed == effect {
            throw Auth34Failure.interrupted
        }
        guard let plan, plan.intent.operation == operation else { throw Auth34Failure.conflict }
        if effect == .cleanup, plan.scope.request != nil {
            let owner = Auth42Owner(plan.intent)
            try deviceEffects.media.purge(owner)
            deviceEffects.schedules.purge(owner)
            deviceEffects.preferences.purge(owner)
        }
        if effect == .saves {
            try deviceEffects.retire(plan.intent)
        }
        if effect == .withdraw {
            let target = plan.intent.mapping.binding
            let actual = external.filter { $0.root == target.root && $0.generation == target.generation }
            guard actual == outgoing else { throw Auth34Failure.conflict }
            external.subtract(outgoing)
            guard external.isDisjoint(with: outgoing) else { throw Auth34Failure.conflict }
        }
        completions[operation, default: [:]][effect, default: 0] += 1
        completed[operation, default: []].insert(effect)
        if lost == effect {
            throw Auth34Failure.interrupted
        }
    }
}

extension Auth34Vault {
    convenience init() {
        self.init(slots: Auth34SlotFixture(), journal: Auth34JournalFixture())
    }
}

extension Auth34Flow {
    @discardableResult
    func review(_ principal: Auth32Principal, session: Session? = nil, provider: Auth34Provider = .google)
        throws -> (UUID, Auth34SDKStorage)
    {
        let (id, sandbox) = try begin(provider)
        let value = try session ?? Auth34SDKFixture.session(subject: principal.subject, generation: UUID())
        try sandbox.store(key: Auth34SDKStorage.key, value: JSONEncoder().encode(value))
        try returned(id, project: principal.project, session: value)
        return (id, sandbox)
    }

    func publish(_ principal: Auth32Principal, session: Session) throws {
        let (id, _) = try review(principal, session: session)
        try inspect(id, evidence: .existing(principal))
        try consent(id)
        try finish(id)
    }

    func finish(_ id: UUID) throws {
        for _ in 0 ..< 8 where phase != .published {
            try advance(id)
        }
        XCTAssertTrue(phase == .published && worker != nil && visible != nil)
    }

    func assertSealed() {
        XCTAssertTrue(visible == nil && worker == nil)
    }

    func assertUnopened() {
        assertSealed()
        XCTAssertTrue(activations == 0 && admissions == 0 && publications == 0)
    }
}

@MainActor
final class Auth34Rig {
    let fixture: Auth33Fixture
    let slots = Auth34SlotFixture()
    let journal = Auth34JournalFixture()
    var flow: Auth34Flow
    let first: Auth32Principal
    let second: Auth32Principal

    init(_ test: XCTestCase, forward: Bool = false) async throws {
        let fx = try await Auth33Fixture(test, history: nil)
        if forward {
            try fx.forward()
        }
        fixture = fx
        first = fx.base.principal(.alpha)
        second = fx.base.principal(.beta)
        flow = try Auth34Flow(
            parent: fx.base.parent,
            vault: Auth34Vault(slots: slots, journal: Auth35JournalView(journal))
        )
    }

    func restart() throws {
        try flow.shutdown()
        flow = try Auth34Flow(
            parent: fixture.base.parent,
            vault: Auth34Vault(slots: slots, journal: Auth35JournalView(journal))
        )
        flow.assertUnopened()
    }

    func images() throws -> [Auth3Observation] {
        try [fixture.observeCurrent(.alpha), fixture.observeCurrent(.beta)]
    }

    func reach(_ target: Auth34Phase, owner: Auth32Principal? = nil) throws {
        let principal = owner ?? first
        let (id, _) = try flow.review(principal)
        if target == .review {
            return
        }
        try flow.inspect(id, evidence: .existing(principal))
        if target == .eligible {
            return
        }
        try flow.consent(id)
        for _ in 0 ..< 8 where flow.phase != target {
            flow.assertSealed()
            try flow.advance(id)
        }
        XCTAssertTrue(flow.phase == target)
    }
}

/// Reconstructed facade over the retained synthetic protected installation.
@MainActor
private final class Auth35JournalView: Auth34Journal {
    private let backing: Auth34JournalFixture
    init(_ backing: Auth34JournalFixture) {
        self.backing = backing
    }

    var exportDrain: (any Auth35Drain)? {
        backing.exportDrain
    }

    var removal: (any Auth35Removal)? {
        backing.removal
    }

    var remoteReceipt: Auth35Receipt? {
        backing.remoteReceipt
    }

    var plan: Auth35Plan? {
        backing.plan
    }

    var lastClosure: UUID {
        backing.lastClosure
    }

    func start(_ plan: Auth35Plan) throws {
        try backing.start(plan)
    }

    func confirmed(_ effect: Auth34Effect, operation: UUID) -> Bool {
        backing.confirmed(effect, operation: operation)
    }

    func read() throws -> Auth34Record {
        try backing.read()
    }

    func write(_ record: Auth34Record) throws {
        try backing.write(record)
    }

    func confirm(_ effect: Auth34Effect, operation: UUID) throws {
        try backing.confirm(effect, operation: operation)
    }
}
