import CryptoKit
import Foundation
@testable import SleepParalysisCompanion

nonisolated enum Auth33Point: CaseIterable {
    case beforeFreeze, frozen, discovered, journaled, protection, backup, backedUp, copy, copied
    case beforeEleven, eleven, beforeTwelve, twelve, beforeThirteen, thirteen
    case beforeFourteen, fourteen, manifest, flush, verified
    case beforeInstall, installed, beforeFence, fenced, beforePublish, published, sealed, boundary
}

nonisolated struct Auth33Migration {
    let request: Auth33Request
    let registry: Auth32Registry
    var parent: URL {
        registry.parent
    }

    var work: URL {
        parent.appendingPathComponent("migration")
    }

    var source: URL {
        parent.appendingPathComponent(request.source.uuidString)
    }

    var destination: URL {
        parent.appendingPathComponent(request.target.uuidString)
    }

    static func run(
        _ request: Auth33Request,
        on coordinator: Auth32LeaseCoordinator,
        grant: Auth32Grant,
        available: UInt64? = nil,
        probe: (Auth33Point) throws -> Void = { _ in }
    ) throws {
        try probe(.beforeFreeze)
        try coordinator.maintenance(grant: grant, source: request.source) { registry, principal, check in
            guard principal == request.principal else { throw Auth32Error.ownership }
            let migration = Self(request: request, registry: registry)
            try migration.execute(available: available, check: check) { point in
                try check()
                try probe(point)
                try check()
            }
        }
    }

    func observe(_ root: URL) throws -> Auth3Observation {
        try Auth33Database.inspect(root, principal: request.principal, profile: request.profile)
    }

    func checkSource() throws {
        guard try Auth32Identity(source, directory: true) == request.directory,
              try Auth33Files.inventory(source, originals: request.originals, source: true) == request.files,
              request.main == request.files["store"], request.lock == request.files["store.settings-worker.lock"]
        else { throw Auth32Error.stale }
        if let current = try Auth33Files.wal(source), current != request.wal {
            throw Auth32Error.stale
        }
    }

    func original(_ fingerprint: Data? = nil) throws -> Auth3Observation {
        try checkSource()
        guard try Auth33Files.originals(source, required: true) == request.originals else { throw Auth32Error.stale }
        let result = try observe(source)
        guard result.fingerprint == request.authorizedFingerprint else { throw Auth32Error.stale }
        guard let marker = result.marker, marker.starts(with: request.principal.seal(root: request.source.uuidString)),
              Data(SHA256.hash(data: marker)) == request.marker,
              fingerprint == nil || fingerprint == result.fingerprint else { throw Auth32Error.corrupt }
        return result
    }

    private func checkFootprints(_ snapshot: Auth32Snapshot) throws {
        let known = Set(snapshot.entries.map(\.root.uuidString)).union(["registry", request.source.uuidString])
        for name in try FileManager.default.contentsOfDirectory(atPath: parent.path) where !known.contains(name) {
            let directory = parent.appendingPathComponent(name)
            _ = try Auth32Identity(directory, directory: true)
            guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
                throw Auth32Error.incomplete
            }
        }
        try validateAuthority(snapshot.entries)
    }

    /// Requires the caller's installation exclusion. Never reenter registry resolution.
    func validateAuthority(_ entries: [Auth32Binding]) throws {
        guard try Auth32Identity(source, directory: true) == request.directory,
              try Auth32Identity(source.appendingPathComponent("store.settings-worker.lock")) == request.lock
        else { throw Auth32Error.stale }
        for entry in entries where entry.root != request.source {
            let directory = parent.appendingPathComponent(entry.root.uuidString)
            guard try Auth32Identity(directory, directory: true) == entry.directory,
                  try Auth32Identity(directory.appendingPathComponent("store")) == entry.main
            else {
                throw Auth32Error.stale
            }
        }
    }

    private func begin(
        _ snapshot: Auth32Snapshot,
        available: UInt64?,
        check: () throws -> Void,
        step: (Auth33Point) throws -> Void
    ) throws -> Auth33Journal {
        guard snapshot.file == request.registry, snapshot.version == 1, request.target != request.source,
              !snapshot.entries.contains(where: { $0.root == request.target }),
              try !FileManager.default.contentsOfDirectory(atPath: parent.path).contains(request.target.uuidString)
        else { throw Auth32Error.conflict }
        try checkFootprints(snapshot)
        let existing = snapshot.entries.first { $0.principal == request.principal }
        if request.generation == 0 {
            guard existing == nil, !snapshot.entries.contains(where: { $0.root == request.source }) else {
                throw Auth32Error.ownership
            }
        } else {
            guard existing?.generation == request.generation, existing?.root == request.source,
                  existing?.directory == request.directory, existing?.main == request.main,
                  existing?.profile == request.profile, existing?.originals == request.originals
            else {
                throw Auth32Error.stale
            }
        }
        let before = try original()
        guard request.generation == 0 || before.version == LocalSchema.currentVersion else {
            throw Auth32Error.migration
        }
        try step(.discovered)
        try Auth33Files.budget(source, available: available)
        try check()
        try Auth33Files.create(work, policy: .complete)
        var journal = try Auth33Journal(
            request: request,
            installation: snapshot.installation,
            workspace: Auth32Identity(work, directory: true),
            previous: snapshot.entries,
            fingerprint: before.fingerprint,
            schema: before.version,
            attempt: UUID()
        )
        try journal.save(parent, phase: .copying, check: check)
        try step(.journaled)
        return journal
    }

    private func execute(available: UInt64?, check: () throws -> Void, step: (Auth33Point) throws -> Void) throws {
        try step(.frozen)
        let snapshot = try registry.maintenanceSnapshot()
        var journal = try restart(snapshot, available: available, check: check, step: step)
        let previous = journal.previous
        func authorized() throws {
            try check()
            try validateAuthority(previous)
        }
        try authorized()
        try install(&journal, check: authorized, step: step)
        let recovery = work.appendingPathComponent(journal.attempt.uuidString).appendingPathComponent("recovery")
        if journal.phase == .publishing {
            try step(.beforePublish)
            try validateFence(journal)
            try verify(destination, journal: journal, against: recover(recovery, journal))
            if snapshot.version == 1 {
                try registry.publish(journal, check: authorized)
                try step(.published)
            }
            try Auth33Files.flush(parent)
            let published = try registry.maintenanceSnapshot()
            try journal.validate(published)
            journal.publication = published.file
            try journal.save(parent, phase: .sealed, check: authorized)
            try step(.sealed)
        }
        try validateFence(journal)
        let current = try registry.maintenanceSnapshot()
        try journal.validate(current)
        guard current.file == journal.publication else { throw Auth32Error.stale }
        if journal.phase == .sealed {
            try verify(destination, journal: journal, against: recover(recovery, journal))
            let sealed = journal
            try journal.save(parent, phase: .forward, check: {
                try authorized()
                try validateFence(sealed)
                guard try registry.maintenanceSnapshot() == current else { throw Auth32Error.stale }
            })
            try step(.boundary)
        }
        guard try registry.resolve(request.principal) == journal.target else { throw Auth32Error.stale }
    }

    private func restart(
        _ snapshot: Auth32Snapshot,
        available: UInt64?,
        check: () throws -> Void,
        step: (Auth33Point) throws -> Void
    ) throws -> Auth33Journal {
        let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        guard names.allSatisfy({ $0 == "registry" || $0 == "migration" || UUID(uuidString: $0)?.uuidString == $0 })
        else { throw Auth32Error.unsafe }
        var journal: Auth33Journal
        if names.contains("migration") {
            journal = try Auth33Journal.read(parent)
            guard journal.request == request, journal.fingerprint == request.authorizedFingerprint else {
                throw Auth32Error.stale
            }
            try validateAuthority(journal.previous)
            if snapshot.version == 3 {
                try journal.validate(snapshot)
                guard journal.phase.rawValue >= Auth33Journal.Phase.publishing.rawValue,
                      journal.publication == nil || journal.publication == snapshot.file
                else {
                    throw Auth32Error.stale
                }
            } else {
                guard snapshot.file == request.registry, snapshot.entries == journal.previous,
                      journal.phase.rawValue <= Auth33Journal.Phase.publishing.rawValue else { throw Auth32Error.stale }
            }
            if journal.phase == .copying {
                // Never reuse or dispose of an incomplete attempt.
                journal.attempt = UUID()
                try journal.save(parent, phase: .copying, check: check)
            }
        } else {
            journal = try begin(snapshot, available: available, check: check, step: step)
        }
        return journal
    }

    private func install(
        _ journal: inout Auth33Journal,
        check: () throws -> Void,
        step: (Auth33Point) throws -> Void
    ) throws {
        let attempt = work.appendingPathComponent(journal.attempt.uuidString)
        let recovery = attempt.appendingPathComponent("recovery")
        let stage = attempt.appendingPathComponent(request.target.uuidString)
        if journal.phase == .copying {
            try prepare(&journal, stage: stage, recovery: recovery, check: check, step: step)
        }
        if journal.phase == .verified {
            try journal.save(parent, phase: .installing, check: check)
        }
        if journal.phase == .installing {
            try step(.beforeInstall)
            let contents = try FileManager.default.contentsOfDirectory(atPath: attempt.path)
            if contents.contains(request.target.uuidString) {
                try verify(stage, journal: journal, against: original(journal.fingerprint))
                try check()
                try Auth33Files.move(stage, destination)
                try step(.installed)
            }
            try Auth33Files.flush(attempt)
            try Auth33Files.flush(parent)
            try verify(destination, journal: journal, against: original(journal.fingerprint))
            let fence = attempt.appendingPathComponent("legacy")
            try checkLegacy(fence)
            if !contents.contains("legacy") {
                try Auth33Files.put(fence)
                try Auth33Fence.prepare(fence)
            }
            try Auth33Fence.verify(fence)
            journal.sentinel = try Auth32Identity(fence)
            try Auth33Files.flush(attempt)
            try journal.save(parent, phase: .fencing, check: check)
        }
        if journal.phase == .fencing {
            try step(.beforeFence)
            let main = source.appendingPathComponent("store")
            let fence = attempt.appendingPathComponent("legacy")
            if try Auth32Identity(main) == request.main {
                let before = try original(journal.fingerprint)
                try verify(destination, journal: journal, against: before)
                guard try recover(recovery, journal) == before,
                      try Auth32Identity(fence) == journal.sentinel else { throw Auth32Error.stale }
                try checkLegacy(fence)
                try Auth33Fence.verify(fence)
                try quiesce(before)
                try check()
                try Auth33Files.move(fence, main, swap: true)
                try step(.fenced)
            }
            try Auth33Files.flush(source)
            try Auth33Files.flush(attempt)
            try validateFence(journal)
            try journal.save(parent, phase: .publishing, check: check)
        }
    }
}

extension Auth33Migration {
    enum RetirementPoint: CaseIterable { case intent, moved, complete }

    /// Retirement removes the verified copy from the recovery namespace. Keep the sealed
    /// evidence until fixture teardown, including after a simulated loss of the receipt.
    static func retire(
        _ request: Auth33Request,
        on coordinator: Auth32LeaseCoordinator,
        grant: Auth32Grant,
        authorization: UUID,
        probe: (RetirementPoint) throws -> Void = { _ in }
    ) throws {
        try coordinator.maintenance(grant: grant, source: request.source) { registry, principal, check in
            guard authorization == request.operation, principal == request.principal else {
                throw Auth32Error.ownership
            }
            let migration = Self(request: request, registry: registry)
            var journal = try Auth33Journal.read(registry.parent)
            guard journal.phase == .forward, journal.request == request else { throw Auth32Error.stale }
            try migration.validateFence(journal)
            for _ in 0 ..< 2 {
                try check()
                guard try registry.resolve(principal) == journal.target else { throw Auth32Error.stale }
            }
            let attempt = migration.work.appendingPathComponent(journal.attempt.uuidString)
            let recovery = attempt.appendingPathComponent("recovery")
            let retired = attempt.appendingPathComponent("retired")
            if journal.retirement == nil {
                _ = try migration.recover(recovery, journal)
                journal.retirement = .started
                try journal.save(registry.parent, phase: .forward, check: check)
                try probe(.intent)
            }
            if journal.retirement == .started {
                if try FileManager.default.contentsOfDirectory(atPath: attempt.path).contains("recovery") {
                    _ = try migration.recover(recovery, journal)
                    try check()
                    try Auth33Files.move(recovery, retired)
                    try probe(.moved)
                }
                _ = try migration.recover(retired, journal)
                try Auth33Files.flush(attempt)
                journal.retirement = .complete
                try journal.save(registry.parent, phase: .forward, check: check)
                try probe(.complete)
            }
            _ = try migration.recover(retired, journal)
        }
    }
}
