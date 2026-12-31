import CryptoKit
import Darwin
import Foundation

nonisolated struct Auth32Principal: Codable, Hashable, Sendable {
    let project: UUID
    let subject: UUID

    /// The v12 schema records the subject only. Bind the independently supplied
    /// project to this synthetic private tree as well as the protected registry.
    func seal(root: String) -> Data {
        Data(SHA256.hash(data: Data((project.uuidString + subject.uuidString + root).utf8)))
    }
}

nonisolated enum Auth32Action: Sendable {
    case inspect, read(UUID), edit(UUID, String), delete(UUID), replay(Auth34WorkerAction)
}

nonisolated struct Auth32Binding: Codable, Equatable, Sendable {
    let principal: Auth32Principal
    let root: UUID
    let generation: UInt64
    let profile: UUID
    let directory: Auth32Identity
    let main: Auth32Identity
    let ready: Bool
    var originals: [String: Data]?
}

nonisolated struct Auth32Snapshot: Codable, Equatable {
    let version: Int
    let installation: Auth32Identity
    let file: Auth32Identity
    let entries: [Auth32Binding]
    var operation: UUID?

    func validate() throws {
        switch version {
        case 1:
            guard operation == nil, entries.allSatisfy({ $0.generation == 1 }) else { throw Auth32Error.version }
        case 3:
            guard operation != nil, entries.allSatisfy({ (1 ... 2).contains($0.generation) }) else {
                throw Auth32Error.version
            }
        default: throw Auth32Error.version
        }
        guard !entries.isEmpty, entries.allSatisfy(\.ready) else { throw Auth32Error.incomplete }
        guard Set(entries.map(\.principal)).count == entries.count,
              Set(entries.map(\.root)).count == entries.count,
              Set(entries.map(\.directory)).count == entries.count,
              Set(entries.map(\.main)).count == entries.count else { throw Auth32Error.conflict }
    }

    func encoded() throws -> Data {
        let body = try PropertyListEncoder().encode(self)
        return Data(SHA256.hash(data: body)) + body
    }
}

/// Installation-private primitive. Only the coordinator issues leases.
/// Provisioning is a separate operation reserved for the synthetic fixture builder.
final nonisolated class Auth32Registry: Sendable {
    let parent: URL
    private let installation: Auth32Identity
    private let descriptor: Int32
    private let mutex = NSLock()
    private let fault: Auth32Error?
    private let beforeOpen: @Sendable () throws -> Void
    private let cleanupPending: @Sendable () -> Bool
    private var index: URL {
        parent.appendingPathComponent("registry")
    }

    init(
        parent: URL,
        fault: Auth32Error? = nil,
        cleanupPending: @escaping @Sendable () -> Bool = { false },
        beforeOpen: @escaping @Sendable () throws -> Void = {}
    ) throws {
        guard parent.deletingLastPathComponent().path ==
            FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path,
            UUID(uuidString: parent.lastPathComponent)?.uuidString == parent.lastPathComponent
        else { throw Auth32Error.unsafe }
        installation = try Auth32Identity(parent, directory: true)
        let handle = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard handle >= 0 else { throw Auth32Error.locked }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            close(handle)
            throw Auth32Error.busy
        }
        descriptor = handle
        self.parent = parent
        self.fault = fault
        self.beforeOpen = beforeOpen
        self.cleanupPending = cleanupPending
    }

    deinit { close(descriptor) }

    func verifyParent() throws {
        if fault == .locked {
            throw Auth32Error.locked
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_dev == installation.device,
              info.st_ino == installation.inode,
              try Auth32Identity(parent, directory: true) == installation else { throw Auth32Error.unsafe }
        guard !cleanupPending() else { throw Auth32Error.incomplete }
    }

    private func load(provisioning: Bool = false) throws -> [Auth32Binding] {
        try verifyParent()
        let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        guard names.contains("registry") else {
            if provisioning, names.allSatisfy({ UUID(uuidString: $0)?.uuidString == $0 }) {
                return []
            }
            throw names.isEmpty ? Auth32Error.empty : Auth32Error.incomplete
        }
        guard names.allSatisfy({ $0 == "registry" || $0 == "migration" || UUID(uuidString: $0)?.uuidString == $0 })
        else {
            throw Auth32Error.unsafe
        }
        let snapshot = try maintenanceSnapshot()
        if snapshot.version == 3 {
            let journal = try Auth33Journal.read(parent)
            guard !provisioning, journal.phase == .forward, journal.publication == snapshot.file else {
                throw Auth32Error.incomplete
            }
            try journal.validate(snapshot)
            try Auth33Files.flush(parent.appendingPathComponent("migration"))
            try Auth33Migration(request: journal.request, registry: self).validateFence(journal)
        } else if names.contains("migration") {
            throw Auth32Error.incomplete
        }
        return snapshot.entries
    }

    func maintenanceSnapshot() throws -> Auth32Snapshot {
        try verifyParent()
        let file = try Auth32Identity(index)
        try Auth32Files.check(index, as: .complete)
        let data = try Auth32Files.contents(index)
        let body = data.dropFirst(32)
        guard Data(SHA256.hash(data: body)) == data.prefix(32),
              let snapshot = try? PropertyListDecoder().decode(Auth32Snapshot.self, from: body),
              snapshot.installation == installation, snapshot.file == file
        else { throw Auth32Error.corrupt }
        try snapshot.validate()
        return snapshot
    }

    func publish(_ journal: Auth33Journal, check: () throws -> Void) throws {
        try mutex.withLock {
            let original = try maintenanceSnapshot()
            guard original.version == 1, original.file == journal.request.registry,
                  original.entries == journal.previous, journal.phase == .publishing,
                  let target = journal.target else { throw Auth32Error.stale }
            let migration = Auth33Migration(request: journal.request, registry: self)
            try migration.validateFence(journal)
            guard try Auth33Files.inventory(migration.destination, originals: journal.request.originals) ==
                journal.targetFiles else { throw Auth32Error.stale }
            _ = try access(.inspect, target, admission: check, commit: {})
            try Auth32Files.replace(index, policy: .complete) { identity in
                let next = Auth32Snapshot(
                    version: 3,
                    installation: installation,
                    file: identity,
                    entries: journal.entries,
                    operation: journal.request.operation
                )
                try next.validate()
                try journal.validate(next)
                return try next.encoded()
            } commit: {
                try check()
                guard try maintenanceSnapshot() == original, try Auth33Journal.read(parent) == journal else {
                    throw Auth32Error.stale
                }
                try migration.validateFence(journal)
                try validate(target)
            }
            try Auth33Files.flush(parent)
        }
    }

    func provision(_ principal: Auth32Principal, root: UUID, profile: UUID) throws {
        try mutex.withLock {
            var records = try load(provisioning: true)
            guard !records.contains(where: { $0.principal == principal || $0.root == root }) else {
                throw Auth32Error.conflict
            }
            let directory = parent.appendingPathComponent(root.uuidString)
            let binding = try Auth32Binding(
                principal: principal,
                root: root,
                generation: 1,
                profile: profile,
                directory: Auth32Identity(directory, directory: true),
                main: Auth32Identity(directory.appendingPathComponent("store")),
                ready: true,
                originals: Auth33Files.originals(directory, required: false)
            )
            _ = try access(.inspect, binding, admission: {}, commit: {})
            records.append(binding)
            try Auth32Files.replace(index, policy: .complete, fault: fault) { identity in
                let snapshot = Auth32Snapshot(version: 1, installation: installation, file: identity, entries: records)
                try snapshot.validate()
                return try snapshot.encoded()
            } commit: {
                try verifyParent()
                try validate(binding)
            }
        }
    }

    func resolve(_ principal: Auth32Principal) throws -> Auth32Binding {
        try mutex.withLock {
            guard let binding = try load().first(where: { $0.principal == principal }) else {
                throw Auth32Error.unknown
            }
            _ = try access(.inspect, binding, admission: {}, commit: {})
            return binding
        }
    }

    private func validate(_ binding: Auth32Binding) throws {
        try verifyParent()
        let directory = parent.appendingPathComponent(binding.root.uuidString)
        guard try Auth32Identity(directory, directory: true) == binding.directory,
              try Auth32Identity(directory.appendingPathComponent("store")) == binding.main
        else { throw Auth32Error.unsafe }
        let roots = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        guard roots.contains(binding.root.uuidString) else { throw Auth32Error.unsafe }
        try Auth32Files.check(directory, as: Auth32Files.owner)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let seal = binding.principal.seal(root: binding.root.uuidString)
        let marker = directory.appendingPathComponent("marker")
        let allowed = ["store", "store-shm", "store-wal", "store-journal", "store.settings-worker.lock", "marker"]
        guard names.contains("store"), names.contains("marker") else { throw Auth32Error.missing }
        for name in names {
            guard allowed.contains(name) || binding.originals?[name] != nil else { throw Auth32Error.unsafe }
            let file = directory.appendingPathComponent(name)
            _ = try Auth32Identity(file)
            if name == "store" || name == "marker" {
                try Auth32Files.check(file, as: Auth32Files.owner)
            }
        }
        if let originals = binding.originals {
            guard try Auth33Files.originals(directory, required: true) == originals else { throw Auth32Error.corrupt }
        }
        guard try Auth32Files.contents(marker).starts(with: seal) else { throw Auth32Error.ownership }
    }

    private func access(
        _ action: Auth32Action,
        _ binding: Auth32Binding,
        admission: () throws -> Void,
        commit: () throws -> Void
    ) throws -> String? {
        try validate(binding)
        let url = parent.appendingPathComponent(binding.root.uuidString).appendingPathComponent("store")
        try beforeOpen()
        try admission()
        return try Auth32Store.perform(
            action,
            url: url,
            owner: (binding.profile, binding.principal.subject),
            verify: {
                try admission()
                try self.validate(binding)
            },
            commit: commit
        )
    }

    func perform(
        _ action: Auth32Action,
        on binding: Auth32Binding,
        admission: () throws -> Void = {},
        commit: () throws -> Void
    ) throws -> String? {
        try mutex.withLock {
            guard try load().contains(binding) else { throw Auth32Error.stale }
            return try access(action, binding, admission: admission, commit: commit)
        }
    }

    func marker(
        on binding: Auth32Binding,
        replacing: Data?,
        admission: () throws -> Void,
        commit: () throws -> Void
    ) throws -> Data {
        try mutex.withLock {
            guard try load().contains(binding) else { throw Auth32Error.stale }
            _ = try access(.inspect, binding, admission: admission, commit: {})
            let url = parent.appendingPathComponent(binding.root.uuidString).appendingPathComponent("marker")
            let prefix = binding.principal.seal(root: binding.root.uuidString)
            try admission()
            let bytes = try Auth32Files.contents(url)
            guard bytes.starts(with: prefix) else { throw Auth32Error.unsafe }
            guard let replacing else { return Data(bytes.dropFirst(prefix.count)) }
            guard replacing.count <= 4096 else { throw Auth32Error.disk }
            let original = try Auth32Identity(url)
            try Auth32Files.replace(url, policy: Auth32Files.owner, payload: { _ in prefix + replacing }, commit: {
                try verifyParent()
                guard try Auth32Identity(url) == original else { throw Auth32Error.unsafe }
                try commit()
            })
            return replacing
        }
    }
}

extension Auth32Registry {
    /// Keep the registry lock through the no-create lookup, including clip metadata.
    /// Inspect never reads check-in contents for presentation or returns an access handle.
    func inspect(_ principal: Auth32Principal, check: () throws -> Void) throws -> Auth34Mapping {
        try mutex.withLock {
            guard let binding = try load().first(where: { $0.principal == principal }) else {
                throw Auth32Error.unknown
            }
            let directory = parent.appendingPathComponent(binding.root.uuidString)
            let mode = try Auth34Store.walMode(directory, binding: binding)
            try beforeOpen()
            let verify = {
                try self.verifyParent()
                guard try Auth34Store.walMode(directory, binding: binding) == mode else { throw Auth32Error.stale }
            }
            try check()
            try verify()
            try validate(binding)
            let (prior, witness) = try Auth32Store.inspectExisting(directory, binding: binding) {
                try verify()
                try self.validate(binding)
            }
            guard prior < .max, try load().contains(binding) else { throw Auth32Error.stale }
            try check()
            return Auth34Mapping(binding: binding, prior: prior, witness: witness)
        }
    }

    func transition(
        _ mapping: Auth34Mapping,
        operation: Auth34Store.Operation,
        check: () throws -> Void,
        commit: () throws -> Void
    ) throws -> Auth34Snapshot {
        try mutex.withLock {
            let binding = mapping.binding
            let directory = parent.appendingPathComponent(binding.root.uuidString)
            let mode = try Auth34Store.walMode(directory, binding: binding)
            func validateCurrent() throws {
                try check()
                guard try self.load().contains(binding) else { throw Auth32Error.stale }
                // A rollback-mode writer owns a transient journal after BEGIN.
                // Check its clean inventory before open, never during its write.
                if mode, try !Auth34Store.walMode(directory, binding: binding) {
                    throw Auth32Error.stale
                }
                try self.validate(binding)
            }
            try validateCurrent()
            try beforeOpen()
            try validateCurrent()
            guard try Auth34Store.walMode(directory, binding: binding) == mode else { throw Auth32Error.stale }
            let url = directory.appendingPathComponent("store")
            return try Auth32Store.transitionExisting(
                url,
                mapping: mapping,
                operation: operation,
                verify: validateCurrent,
                commit: commit
            )
        }
    }
}
