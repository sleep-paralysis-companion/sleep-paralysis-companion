import Darwin
import Foundation
@testable import SleepParalysisCompanion

/// Disposable export directories belong to one accepted generation and one mapping.
/// This model is process-local and does not provide a persistent ownership manifest.
@MainActor
final class Auth35Exports: Auth35Drain {
    private struct Area {
        let binding: Auth32Binding
        let generation: UUID
        let directory: URL
        let identity: Auth32Identity
        var files: [String: Auth32Identity] = [:]
        var usedNames: Set<String> = []
        var artifacts: [String: ExportArtifact] = [:]
        var pendingRemoval: Set<String> = []
        var attemptedRemoval: Set<String> = []
        var writers: Set<UUID> = []
        var retiring = false
    }

    private let parent: URL
    private let parentIdentity: Auth32Identity
    private var areas: [UUID: Area] = [:]
    private var issued: Set<UUID> = []
    private let files: any Auth35ExportIO
    private(set) var unlinkAttempts = 0
    private(set) var unlinkCompletions = 0

    init(parent: URL, files: any Auth35ExportIO) throws {
        self.files = files
        guard UUID(uuidString: parent.lastPathComponent) != nil,
              parent.deletingLastPathComponent().path == FileManager.default.temporaryDirectory
              .resolvingSymlinksInPath().path,
              parent.path == parent.resolvingSymlinksInPath().path else { throw Auth34Failure.denied }
        self.parent = parent
        parentIdentity = try Auth32Identity(parent, directory: true)
        try Auth32Files.check(parent, as: .complete)
    }

    func register(ticket: Auth34Ticket, binding: Auth32Binding, flow: Auth34Flow) throws {
        guard flow.isCurrent(ticket), flow.visible?.binding == binding, ticket.principal == binding.principal,
              !issued.contains(ticket.generation) else { throw Auth34Failure.denied }
        try validateParent()
        let directory = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Auth32Files.protect(directory, as: .complete)
        areas[ticket.generation] = try Area(
            binding: binding,
            generation: ticket.generation,
            directory: directory,
            identity: Auth32Identity(directory, directory: true)
        )
        issued.insert(ticket.generation)
    }

    func start(ticket: Auth34Ticket, flow: Auth34Flow) throws -> UUID {
        guard flow.isCurrent(ticket), var area = areas[ticket.generation], !area.retiring,
              area.binding.principal == ticket.principal else { throw Auth34Failure.denied }
        try validate(area)
        let request = UUID()
        guard area.writers.insert(request).inserted else { throw Auth34Failure.conflict }
        areas[ticket.generation] = area
        return request
    }

    /// The service runs synchronously here. A caller can pause on either side of this call.
    func write(_ request: UUID, ticket: Auth34Ticket, flow: Auth34Flow) throws -> ExportArtifact {
        guard flow.isCurrent(ticket), var area = areas[ticket.generation], !area.retiring,
              area.writers.contains(request), area.binding.principal == ticket.principal,
              let visible = flow.visible, visible.binding == area.binding
        else { throw Auth34Failure.denied }
        let snapshot = try files.projection(flow.exportSnapshot(ticket))
        guard snapshot.settings.profileID == area.binding.profile,
              snapshot.checkIns.allSatisfy({ $0.profileID == area.binding.profile }) else { throw Auth34Failure.denied }
        try validate(area)
        let expected = "spc-export-\(request.uuidString.lowercased()).zip"
        guard !area.usedNames.contains(expected), area.files[expected] == nil,
              !FileManager.default.fileExists(atPath: area.directory.appendingPathComponent(expected).path)
        else { throw Auth34Failure.conflict }
        let service = LocalExportService(
            clock: files.clock,
            identifier: files.identifier(request),
            protection: Auth35ExportProtection()
        )
        let artifact = try service.create(snapshot: snapshot, profileID: area.binding.profile, in: area.directory)
        guard artifact.archiveURL == area.directory.appendingPathComponent(expected) else {
            throw Auth34Failure.conflict
        }
        area.usedNames.insert(expected)
        area.files[expected] = try Auth32Identity(artifact.archiveURL)
        area.artifacts[expected] = artifact
        areas[ticket.generation] = area
        try validate(area)
        guard flow.isCurrent(ticket) else { throw Auth34Failure.denied }
        return artifact
    }

    /// Completion withdraws the writer even when its result can no longer be delivered.
    func finish(_ request: UUID, ticket: Auth34Ticket, flow: Auth34Flow, artifact: ExportArtifact?) throws -> URL? {
        guard var area = areas[ticket.generation], area.writers.remove(request) != nil else {
            throw Auth34Failure.denied
        }
        areas[ticket.generation] = area
        guard !area.retiring, flow.isCurrent(ticket), let artifact else { return nil }
        return try share(request, ticket: ticket, flow: flow, artifact: artifact)
    }

    func share(_ request: UUID, ticket: Auth34Ticket, flow: Auth34Flow, artifact: ExportArtifact) throws -> URL {
        guard flow.isCurrent(ticket), let area = areas[ticket.generation], !area.retiring,
              !area.writers.contains(request), artifact.metadata.id == request,
              artifact.metadata.profileID == area.binding.profile,
              artifact.metadata.expiresAt > files.clock.now(),
              area.artifacts[artifact.archiveURL.lastPathComponent] == artifact,
              !area.pendingRemoval.contains(artifact.archiveURL.lastPathComponent) else { throw Auth34Failure.denied }
        try validate(area)
        guard artifact.archiveURL.lastPathComponent == "spc-export-\(request.uuidString.lowercased()).zip",
              try Auth32Identity(artifact.archiveURL) == area.files[artifact.archiveURL.lastPathComponent],
              artifact.archiveURL.deletingLastPathComponent() == area.directory else { throw Auth34Failure.denied }
        return artifact.archiveURL
    }

    /// A pending removal is retained until actual absence has been observed.
    func remove(_ request: UUID, ticket: Auth34Ticket, flow: Auth34Flow, artifact: ExportArtifact) throws {
        guard flow.isCurrent(ticket), var area = areas[ticket.generation], !area.retiring,
              artifact.metadata.id == request, area.artifacts[artifact.archiveURL.lastPathComponent] == artifact,
              artifact.archiveURL.deletingLastPathComponent() == area.directory else { throw Auth34Failure.denied }
        let name = artifact.archiveURL.lastPathComponent
        if !area.pendingRemoval.contains(name) {
            _ = try share(request, ticket: ticket, flow: flow, artifact: artifact)
            area.pendingRemoval.insert(name)
            areas[ticket.generation] = area
        }
        try validate(area)
        if try !absent(artifact.archiveURL) {
            guard try Auth32Identity(artifact.archiveURL) == area.files[name] else { throw Auth34Failure.conflict }
            area.attemptedRemoval.insert(name)
            areas[ticket.generation] = area
            unlinkAttempts += 1
            try files.unlinkOwned(artifact.archiveURL)
            guard try absent(artifact.archiveURL) else { throw Auth34Failure.conflict }
            unlinkCompletions += 1
        } else if area.attemptedRemoval.contains(name) {
            unlinkCompletions += 1
        } else {
            throw Auth34Failure.conflict
        }
        area.attemptedRemoval.remove(name)
        area.files.removeValue(forKey: name)
        area.artifacts.removeValue(forKey: name)
        area.pendingRemoval.remove(name)
        areas[ticket.generation] = area
        try validate(area)
    }

    func drain(_ intent: Auth34Intent) throws {
        guard var area = areas[intent.stamp.generation], area.binding == intent.mapping.binding,
              area.binding.principal == intent.stamp.principal else { throw Auth34Failure.denied }
        try validate(area)
        area.retiring = true
        areas[intent.stamp.generation] = area
        guard area.writers.isEmpty else { throw Auth34Failure.busy }
        for name in area.files.keys.sorted() {
            let file = area.directory.appendingPathComponent(name)
            try validate(area)
            if try !absent(file) {
                guard try Auth32Identity(file) == area.files[name] else { throw Auth34Failure.conflict }
                area.pendingRemoval.insert(name)
                area.attemptedRemoval.insert(name)
                areas[intent.stamp.generation] = area
                unlinkAttempts += 1
                try files.unlinkOwned(file)
                guard try absent(file) else { throw Auth34Failure.conflict }
                unlinkCompletions += 1
            } else if area.attemptedRemoval.contains(name) {
                unlinkCompletions += 1
            } else {
                throw Auth34Failure.conflict
            }
            guard try absent(file) else { throw Auth34Failure.conflict }
            area.files.removeValue(forKey: name)
            area.artifacts.removeValue(forKey: name)
            area.pendingRemoval.remove(name)
            area.attemptedRemoval.remove(name)
            areas[intent.stamp.generation] = area
        }
        try validate(area)
    }

    private func absent(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            return false
        }
        guard errno == ENOENT else { throw Auth34Failure.locked }
        return true
    }

    private func validateParent() throws {
        guard try Auth32Identity(parent, directory: true) == parentIdentity else { throw Auth34Failure.conflict }
        try Auth32Files.check(parent, as: .complete)
    }

    private func validate(_ area: Area) throws {
        try validateParent()
        guard area.directory.deletingLastPathComponent() == parent,
              try Auth32Identity(area.directory, directory: true) == area.identity else { throw Auth34Failure.conflict }
        try Auth32Files.check(area.directory, as: .complete)
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: area.directory.path))
        let expected = Set(area.files.keys)
        let allowedMissing = area.attemptedRemoval
        guard names.isSubset(of: expected), expected.subtracting(names).isSubset(of: allowedMissing)
        else { throw Auth34Failure.conflict }
        for name in names {
            let file = area.directory.appendingPathComponent(name)
            guard try Auth32Identity(file) == area.files[name] else { throw Auth34Failure.conflict }
            try Auth32Files.check(file, as: .complete)
        }
    }
}

private nonisolated struct Auth35ExportProtection: ProtectedFileApplying {
    func applyProtection(to url: URL, kind: ProtectedFileKind) throws {
        guard case .sensitiveTemporaryExport = kind else { throw Auth34Failure.denied }
        try Auth32Files.protect(url, as: .complete)
    }
}

@MainActor
protocol Auth35ExportIO {
    var clock: any Phase1BClock { get }
    func identifier(_ request: UUID) -> any IdentifierGenerating
    func projection(_ snapshot: Auth34Snapshot) throws -> LocalExportSnapshot
    func unlinkOwned(_ file: URL) throws
}
