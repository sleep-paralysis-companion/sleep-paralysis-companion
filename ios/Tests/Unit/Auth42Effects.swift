import Foundation
@testable import SleepParalysisCompanion

nonisolated struct Auth42Owner: Hashable, Codable, Sendable {
    let root: UUID
    let store: UInt64
    let generation: UUID
    let operation: UUID
}

extension Auth42Owner {
    init(_ intent: Auth34Intent) {
        self.init(
            root: intent.mapping.binding.root,
            store: intent.mapping.binding.generation,
            generation: intent.stamp.generation,
            operation: intent.operation
        )
    }
}

/// Retained with the synthetic installation journal, including across flow reconstruction.
@MainActor
final class Auth42Effects {
    let media = Auth43Media()
    let schedules = Auth42Schedules()
    let surfaces = Auth42Surfaces()
    let preferences = Auth44Preferences()
    private(set) var active: Auth42Owner?
    private(set) var residual: Auth42Owner?
    private var reconciled: Auth42Owner?
    private var dirty = false
    var beforeReconcile: (() -> Void)?

    func open(_ owner: Auth42Owner) throws {
        guard residual == nil, active == nil || active == owner else { throw Auth34Failure.conflict }
        guard active == nil else { return }
        active = owner
        media.audio.activate(owner)
        surfaces.activate(owner)
        preferences.open(owner)
    }

    func persist(_ proposed: [AlarmSchedule], owner: Auth42Owner) throws {
        guard active == owner else { throw Auth34Failure.conflict }
        try schedules.persist(proposed, owner: owner)
        dirty = true
    }

    func reconcile(_ owner: Auth42Owner) throws {
        guard active == owner else { throw Auth34Failure.conflict }
        guard reconciled != owner || dirty else { return }
        beforeReconcile?()
        guard active == owner else { throw Auth34Failure.conflict }
        dirty = false
        if reconciled != owner {
            reconciled = owner
            try schedules.activate(owner)
        }
        try schedules.reconcile(owner)
    }

    func seal(_ intent: Auth34Intent) {
        let owner = Auth42Owner(intent)
        guard active == owner else { return }
        active = nil
        residual = owner
        media.seal(owner)
        surfaces.seal(owner)
        schedules.seal(owner)
        preferences.seal(owner)
    }

    func retire(_ intent: Auth34Intent) throws {
        let owner = Auth42Owner(intent)
        guard active == nil else { throw Auth34Failure.conflict }
        guard let residual else { return }
        guard residual == owner else { throw Auth34Failure.conflict }
        try media.audio.retire(owner)
        try surfaces.retire(owner)
        try schedules.retire(owner)
        self.residual = nil
        reconciled = nil
        dirty = false
    }
}
