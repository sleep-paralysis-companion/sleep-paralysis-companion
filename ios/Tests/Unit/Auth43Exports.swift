import Foundation
@testable import SleepParalysisCompanion

/// Synthetic shell boundary. The wrapped journal is retained across flow reconstruction;
/// it is not a shipping or durable ownership manifest.
@MainActor
final class Auth43Exports: Auth35Drain {
    private let exports: Auth35Exports
    var unlinkAttempts: Int {
        exports.unlinkAttempts
    }

    var unlinkCompletions: Int {
        exports.unlinkCompletions
    }

    private var intents: [UUID: Auth34Intent] = [:]
    private var owners: [UUID: Auth42Owner] = [:]

    init(parent: URL, files: Auth35ExportFixture) throws {
        exports = try Auth35Exports(parent: parent, files: files)
    }

    func register(intent: Auth34Intent, ticket: Auth34Ticket, flow: Auth34Flow) throws {
        guard flow.isCurrent(ticket), flow.presentedIntent == intent,
              ticket.generation == intent.stamp.generation, ticket.principal == intent.stamp.principal,
              flow.visible?.binding == intent.mapping.binding else { throw Auth34Failure.denied }
        if let existing = intents[ticket.generation] {
            guard existing == intent, owners[ticket.generation] == Auth42Owner(intent) else {
                throw Auth34Failure.conflict
            }
            return
        }
        try exports.register(ticket: ticket, binding: intent.mapping.binding, flow: flow)
        intents[ticket.generation] = intent
        owners[ticket.generation] = Auth42Owner(intent)
    }

    private func current(_ ticket: Auth34Ticket, _ flow: Auth34Flow) throws {
        guard let intent = intents[ticket.generation], owners[ticket.generation] == Auth42Owner(intent),
              ticket.principal == intent.stamp.principal, flow.isCurrent(ticket),
              flow.presentedIntent == intent else { throw Auth34Failure.denied }
    }

    func start(ticket: Auth34Ticket, flow: Auth34Flow) throws -> UUID {
        try current(ticket, flow)
        return try exports.start(ticket: ticket, flow: flow)
    }

    func write(_ request: UUID, ticket: Auth34Ticket, flow: Auth34Flow) throws -> ExportArtifact {
        try current(ticket, flow)
        return try exports.write(request, ticket: ticket, flow: flow)
    }

    func finish(_ request: UUID, ticket: Auth34Ticket, flow: Auth34Flow, artifact: ExportArtifact?) throws -> URL? {
        guard let intent = intents[ticket.generation], owners[ticket.generation] == Auth42Owner(intent),
              ticket.principal == intent.stamp.principal else { throw Auth34Failure.denied }
        // Always withdraw an admitted writer, including after sealing. The wrapped
        // implementation suppresses delivery when its ticket is no longer current.
        let valid = (try? current(ticket, flow)) != nil
        let result = try exports.finish(request, ticket: ticket, flow: flow, artifact: valid ? artifact : nil)
        guard valid else { return nil }
        try current(ticket, flow)
        return result
    }

    func share(_ request: UUID, ticket: Auth34Ticket, flow: Auth34Flow, artifact: ExportArtifact) throws -> URL {
        try current(ticket, flow)
        return try exports.share(request, ticket: ticket, flow: flow, artifact: artifact)
    }

    func remove(_ request: UUID, ticket: Auth34Ticket, flow: Auth34Flow, artifact: ExportArtifact) throws {
        try current(ticket, flow)
        try exports.remove(request, ticket: ticket, flow: flow, artifact: artifact)
    }

    func drain(_ intent: Auth34Intent) throws {
        guard intents[intent.stamp.generation] == intent,
              owners[intent.stamp.generation] == Auth42Owner(intent) else { throw Auth34Failure.denied }
        try exports.drain(intent)
    }
}
