import Darwin
import Foundation

private enum Auth35RemovalPhase: Int, Codable { case prepared, detached, removing, removed }

/// Synthetic-only retirement journal. The caller retains a protected journal directory
/// across flow reconstruction and supplies the original, independently verified intent.
@MainActor
final class Auth35LocalRemoval: Auth35Removal {
    private struct Receipt: Codable {
        let request: UUID
        let operation: UUID
        let principal: Auth32Principal
        let mapping: Auth34Mapping
        let snapshot: Auth32Snapshot
        let acceptedMapping: Auth34Mapping
        let files: [String: Auth32Identity]
        var phase: Auth35RemovalPhase
        var remaining: [String]
        var pending: String?
        var replacement: Auth32Identity?
    }

    private var committed: Auth32Identity?
    private var expectedBytes: Data?
    private let parent: URL
    private let journalDirectory: URL
    private let journalIdentity: Auth32Identity
    private var journal: URL {
        journalDirectory.appendingPathComponent("retirement")
    }

    init(parent: URL, journalDirectory: URL) throws {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        guard parent.deletingLastPathComponent() == temporary,
              journalDirectory.deletingLastPathComponent() == temporary,
              parent != journalDirectory,
              UUID(uuidString: journalDirectory.lastPathComponent)?.uuidString == journalDirectory.lastPathComponent
        else { throw Auth32Error.unsafe }
        self.parent = parent
        self.journalDirectory = journalDirectory
        journalIdentity = try Auth32Identity(journalDirectory, directory: true)
        try Auth32Files.check(journalDirectory, as: .complete)
    }

    func remove(
        _ intent: Auth34Intent,
        request: UUID,
        snapshot: Auth32Snapshot,
        coordinator: Auth32LeaseCoordinator
    ) throws {
        let grant = Auth32Grant(verified: [intent.stamp.principal])
        try coordinator.retirementMaintenance(grant: grant) { registry, principal, check in
            guard principal == intent.stamp.principal,
                  registry.parent == self.parent else { throw Auth32Error.ownership }
            try check()
            if try self.read() == nil {
                guard try registry.maintenanceSnapshot() == snapshot else { throw Auth32Error.stale }
                // A v3 registry depends on the migration fence and retained original copies.
                guard snapshot.version == 1 else { throw Auth32Error.migration }
                let binding = intent.mapping.binding
                guard snapshot.entries.contains(binding), binding.principal == principal,
                      try registry.resolve(principal) == binding,
                      let originals = binding.originals else { throw Auth32Error.stale }
                let acceptedMapping = try registry.inspect(principal, check: check)
                guard acceptedMapping.binding == binding,
                      acceptedMapping.prior == intent.mapping.prior + 1 else { throw Auth32Error.stale }
                let root = self.root(binding)
                let files = try self.inventory(root, originals: originals)
                let ordered = files.keys.filter { $0 != "store.settings-worker.lock" }.sorted()
                    + ["store.settings-worker.lock"]
                let receipt = Receipt(
                    request: request,
                    operation: intent.operation,
                    principal: principal,
                    mapping: intent.mapping,
                    snapshot: snapshot,
                    acceptedMapping: acceptedMapping,
                    files: files,
                    phase: .prepared,
                    remaining: ordered,
                    pending: nil,
                    replacement: nil
                )
                try self.write(receipt)
                throw Auth34Failure.interrupted
            }
            guard var receipt = try self.read(), receipt.request == request,
                  receipt.operation == intent.operation, receipt.principal == principal,
                  receipt.mapping == intent.mapping, receipt.snapshot == snapshot else { throw Auth32Error.conflict }
            try check()
            if receipt.phase == .prepared {
                try self.detach(&receipt, registry: registry, check: check)
                throw Auth34Failure.interrupted
            }
            try self.verifyDetached(receipt, registry: registry)
            if receipt.phase == .detached || receipt.phase == .removing {
                try self.unlinkNext(&receipt, check: check)
                throw Auth34Failure.interrupted
            }
            guard receipt.phase == .removed else { throw Auth32Error.incomplete }
            try self.requireAbsent(self.root(receipt.mapping.binding))
        }
    }

    private func root(_ binding: Auth32Binding) -> URL {
        parent.appendingPathComponent(binding.root.uuidString, isDirectory: true)
    }

    private func inventory(_ root: URL, originals: [String: Data]) throws -> [String: Auth32Identity] {
        var files = try Auth33Files.inventory(root, originals: originals, source: true)
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: root.path))
        let sidecars: Set = ["store-wal", "store-shm"]
        guard names == Set(files.keys) || names == Set(files.keys).union(sidecars) else {
            throw Auth32Error.incomplete
        }
        for name in sidecars where names.contains(name) {
            files[name] = try Auth32Identity(root.appendingPathComponent(name))
        }
        return files
    }

    private func verifyJournal() throws {
        guard try Auth32Identity(journalDirectory, directory: true) == journalIdentity else { throw Auth32Error.stale }
        try Auth32Files.check(journalDirectory, as: .complete)
        let names = try FileManager.default.contentsOfDirectory(atPath: journalDirectory.path)
        guard names.isEmpty || names == ["retirement"] else { throw Auth32Error.unsafe }
    }

    private func read() throws -> Receipt? {
        try verifyJournal()
        guard try FileManager.default.contentsOfDirectory(atPath: journalDirectory.path).contains("retirement")
        else {
            guard committed == nil else { throw Auth32Error.missing }
            return nil
        }
        guard try Auth32Identity(journal) == committed, try Auth32Files.contents(journal) == expectedBytes
        else { throw Auth32Error.stale }
        try Auth32Files.check(journal, as: .complete)
        guard let value = try? PropertyListDecoder().decode(Receipt.self, from: Auth32Files.contents(journal))
        else { throw Auth32Error.corrupt }
        return value
    }

    private func write(_ receipt: Receipt) throws {
        try verifyJournal()
        let bytes = try PropertyListEncoder().encode(receipt)
        var staged: Auth32Identity?
        try Auth32Files.replace(journal, policy: .complete) { identity in
            staged = identity
            return bytes
        } commit: {
            guard try Auth32Identity(self.journalDirectory, directory: true) == self.journalIdentity,
                  let staged else { throw Auth32Error.stale }
            try Auth32Files.check(self.journalDirectory, as: .complete)
            let names = try FileManager.default.contentsOfDirectory(atPath: self.journalDirectory.path)
            let pending = names.filter { $0 != "retirement" }
            guard pending.count == 1, let name = pending.first,
                  try Auth32Identity(self.journalDirectory.appendingPathComponent(name)) == staged,
                  names.contains("retirement") == (self.committed != nil),
                  (try? Auth32Identity(self.journal)) == self.committed else { throw Auth32Error.stale }
        }
        committed = staged
        expectedBytes = bytes
        _ = try read()
        try Auth33Files.flush(journalDirectory)
    }

    private func retiredBytes(_ receipt: Receipt) -> Data {
        Data(("SPC synthetic retirement " + receipt.operation.uuidString).utf8)
    }

    private func verifyDetached(_ receipt: Receipt, registry: Auth32Registry) throws {
        let index = parent.appendingPathComponent("registry")
        guard let replacement = receipt.replacement, try Auth32Identity(index) == replacement else {
            throw Auth32Error.stale
        }
        let survivors = receipt.snapshot.entries.filter { $0 != receipt.mapping.binding }
        if survivors.isEmpty {
            guard try Auth32Files.contents(index) == retiredBytes(receipt) else { throw Auth32Error.corrupt }
            try Auth32Files.check(index, as: .complete)
        } else {
            let current = try registry.maintenanceSnapshot()
            guard current.version == 1, current.installation == receipt.snapshot.installation,
                  current.entries == survivors, current.file == replacement else { throw Auth32Error.stale }
        }
    }

    private func detach(_ receipt: inout Receipt, registry: Auth32Registry, check: () throws -> Void) throws {
        let index = parent.appendingPathComponent("registry")
        let current = try Auth32Identity(index)
        if current == receipt.snapshot.file {
            let worker = try Auth33Worker(parent: parent, source: receipt.mapping.binding.root)
            defer { withExtendedLifetime(worker) {} }
            guard try registry.maintenanceSnapshot() == receipt.snapshot,
                  try registry.resolve(receipt.principal) == receipt.mapping.binding,
                  try registry.inspect(receipt.principal, check: check) == receipt.acceptedMapping,
                  try inventory(root(receipt.mapping.binding), originals: receipt.mapping.binding.originals ?? [:])
                  == receipt.files else { throw Auth32Error.stale }
            let survivors = receipt.snapshot.entries.filter { $0 != receipt.mapping.binding }
            try Auth32Files.replace(index, policy: .complete) { identity in
                if survivors.isEmpty {
                    return self.retiredBytes(receipt)
                }
                let next = Auth32Snapshot(
                    version: 1,
                    installation: receipt.snapshot.installation,
                    file: identity,
                    entries: survivors
                )
                try next.validate()
                return try next.encoded()
            } commit: {
                try check()
                guard try registry.maintenanceSnapshot() == receipt.snapshot else { throw Auth32Error.stale }
            }
            try Auth33Files.flush(parent)
            // Model termination after the atomic replacement and before its receipt.
            throw Auth34Failure.interrupted
        }
        // A durable intent and exact replacement content reconcile a lost rename reply.
        receipt.replacement = try Auth32Identity(index)
        try verifyDetached(receipt, registry: registry)
        receipt.phase = .detached
        try write(receipt)
    }

    private func requireAbsent(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) != 0, errno == ENOENT else { throw Auth32Error.incomplete }
    }

    private func removeDirectory(_ receipt: inout Receipt, directory: URL, check: () throws -> Void) throws {
        if receipt.pending == nil {
            guard try Auth32Identity(directory, directory: true) == receipt.mapping.binding.directory,
                  try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty
            else {
                throw Auth32Error.unsafe
            }
            receipt.pending = "."
            try write(receipt)
        }
        guard receipt.pending == "." else { throw Auth32Error.conflict }
        if (try? Auth32Identity(directory, directory: true)) != nil {
            guard try Auth32Identity(directory, directory: true) == receipt.mapping.binding.directory,
                  try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty
            else {
                throw Auth32Error.unsafe
            }
            try check()
            guard rmdir(directory.path) == 0 else { throw Auth32Error.locked }
            try Auth33Files.flush(parent)
            throw Auth34Failure.interrupted
        }
        try requireAbsent(directory)
        receipt.phase = .removed
        receipt.pending = nil
        try write(receipt)
    }

    private func unlinkNext(_ receipt: inout Receipt, check: () throws -> Void) throws {
        let directory = root(receipt.mapping.binding)
        if receipt.remaining.isEmpty {
            try removeDirectory(&receipt, directory: directory, check: check)
            return
        }
        let name = receipt.remaining[0]
        guard let expected = receipt.files[name], receipt.pending == nil || receipt.pending == name,
              try Auth32Identity(directory, directory: true) == receipt.mapping.binding.directory
        else {
            throw Auth32Error.stale
        }
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: directory.path))
        let remaining = Set(receipt.remaining)
        guard names == remaining || receipt.pending == name && names == remaining.subtracting([name])
        else { throw Auth32Error.unsafe }
        if receipt.pending == nil {
            guard try Auth32Identity(directory.appendingPathComponent(name)) == expected
            else { throw Auth32Error.stale }
            receipt.pending = name
            receipt.phase = .removing
            try write(receipt)
        }
        let file = directory.appendingPathComponent(name)
        if names.contains(name) {
            let worker = try Auth33Worker(parent: parent, source: receipt.mapping.binding.root)
            guard try Auth32Identity(file) == expected else { throw Auth32Error.stale }
            if name != "store-wal", name != "store-shm" {
                try Auth32Files.check(file, as: Auth32Files.owner)
            }
            try check()
            guard unlink(file.path) == 0 else { throw Auth32Error.locked }
            try Auth33Files.flush(directory)
            withExtendedLifetime(worker) {}
            throw Auth34Failure.interrupted
        }
        try requireAbsent(file)
        receipt.remaining.removeFirst()
        receipt.pending = nil
        try write(receipt)
    }
}
