import CryptoKit
import Foundation

nonisolated struct Auth33Request: Codable, Equatable, Sendable {
    let operation: UUID
    let principal: Auth32Principal
    let profile: UUID
    let source: UUID
    let target: UUID
    let generation: UInt64
    let registry: Auth32Identity
    let directory: Auth32Identity
    let main: Auth32Identity
    let lock: Auth32Identity
    let files: [String: Auth32Identity]
    let originals: [String: Data]
    let marker: Data
    let authorizedFingerprint: Data
    let wal: Auth33Files.WAL?

    func binding(at root: URL) throws -> Auth32Binding {
        guard generation < .max else { throw Auth32Error.version }
        return try Auth32Binding(
            principal: principal,
            root: target,
            generation: generation + 1,
            profile: profile,
            directory: Auth32Identity(root, directory: true),
            main: Auth32Identity(root.appendingPathComponent("store")),
            ready: true,
            originals: originals
        )
    }
}

nonisolated struct Auth33Journal: Codable, Equatable {
    enum Phase: Int, Codable {
        case copying, verified, installing, fencing, publishing, sealed, forward
    }

    let request: Auth33Request
    let installation: Auth32Identity
    let workspace: Auth32Identity
    let previous: [Auth32Binding]
    let fingerprint: Data
    let schema: Int
    var attempt: UUID
    enum Retirement: Codable { case started, complete }
    var retirement: Retirement?
    var phase = Phase.copying
    var target: Auth32Binding?
    var recoveryFiles: [String: Auth32Identity]?
    var targetFiles: [String: Auth32Identity]?
    var recovery: Auth32Identity?
    var sentinel: Auth32Identity?
    var publication: Auth32Identity?
    var file: Auth32Identity?

    var entries: [Auth32Binding] {
        previous.filter { $0.principal != request.principal } + [target].compactMap(\.self)
    }

    static func read(_ parent: URL) throws -> Self {
        let work = parent.appendingPathComponent("migration")
        let url = work.appendingPathComponent("journal")
        let directory = try Auth32Identity(work, directory: true)
        try Auth32Files.check(work, as: .complete)
        let identity = try Auth32Identity(url)
        try Auth32Files.check(url, as: .complete)
        let data = try Auth32Files.contents(url)
        let bytes = data.dropFirst(32)
        guard Data(SHA256.hash(data: bytes)) == data.prefix(32),
              let result = try? PropertyListDecoder().decode(Self.self, from: bytes),
              result.file == identity, result.workspace == directory,
              try result.installation == Auth32Identity(parent, directory: true)
        else { throw Auth32Error.corrupt }
        return result
    }

    mutating func save(_ parent: URL, phase next: Phase, check: () throws -> Void) throws {
        let work = parent.appendingPathComponent("migration")
        let url = work.appendingPathComponent("journal")
        guard next.rawValue >= phase.rawValue else { throw Auth32Error.stale }
        var copy = self
        copy.phase = next
        try Auth32Files.replace(url, policy: .complete) { identity in
            copy.file = identity
            let body = try PropertyListEncoder().encode(copy)
            return Data(SHA256.hash(data: body)) + body
        } commit: {
            try check()
            guard try Auth32Identity(work, directory: true) == workspace else { throw Auth32Error.stale }
            if let file {
                guard try Self.read(parent).file == file else { throw Auth32Error.stale }
            } else {
                guard try !FileManager.default.contentsOfDirectory(atPath: work.path).contains("journal") else {
                    throw Auth32Error.conflict
                }
            }
        }
        try Auth33Files.flush(work)
        guard try Self.read(parent) == copy else { throw Auth32Error.corrupt }
        self = copy
    }

    func validate(_ snapshot: Auth32Snapshot) throws {
        let prior = previous.filter { $0.principal == request.principal }
        guard fingerprint == request.authorizedFingerprint, let target, target.principal == request.principal,
              target.profile == request.profile,
              target.root == request.target, request.target != request.source,
              request.generation < .max, target.generation == request.generation + 1,
              previous.allSatisfy({ $0.generation == 1 && $0.ready && $0.root != request.target }),
              snapshot.entries == entries, snapshot.operation == request.operation,
              snapshot.installation == installation else { throw Auth32Error.conflict }
        if request.generation == 0 {
            guard prior.isEmpty, !previous.contains(where: { $0.root == request.source }) else {
                throw Auth32Error.conflict
            }
        } else {
            guard prior.count == 1, prior.first?.generation == request.generation,
                  prior.first?.root == request.source, prior.first?.profile == request.profile,
                  prior.first?.main == request.main, prior.first?.directory == request.directory
            else {
                throw Auth32Error.stale
            }
        }
    }
}
