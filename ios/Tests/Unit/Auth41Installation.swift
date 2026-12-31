import Foundation
@testable import SleepParalysisCompanion
import Supabase

/// The only installation adapter. Its flow owns the lease, credential slots,
/// cleanup plan and terminal receipt. No shipping SDK or shared Keychain client.
@MainActor
final class Auth41Installation: InstallationSessionAuthority {
    private let flow: Auth34Flow
    private let journal: Auth34JournalFixture
    private var provider = AuthenticationProvider.google
    private(set) var sandbox: Auth34SDKStorage?
    private(set) var selections = 0

    init(_ rig: Auth34Rig) {
        rig.slots.installIdentityStore()
        flow = rig.flow
        journal = rig.journal
    }

    func restorePresentation() throws -> InstallationPresentation {
        if flow.phase == .blocked {
            switch try journal.read() {
            case .closed:
                try flow.recheckClosed()
            case .presented:
                try finish(flow.recover())
            case .closing:
                try flow.resumeClosing()
            default:
                throw Auth34Failure.denied
            }
        }
        if flow.phase == .signedOut {
            try flow.verifyChooser()
            return .chooser
        }
        if flow.phase == .closing, let plan = journal.plan {
            return .closing(plan.intent.operation)
        }
        return try projection()
    }

    func choose(_ provider: AuthenticationProvider) throws -> UUID {
        let (attempt, storage) = try flow.begin(provider == .apple ? .apple : .google)
        self.provider = provider
        sandbox = storage
        selections += 1
        return attempt
    }

    func returned(_ attempt: UUID, owner: Auth32Principal) async throws {
        guard flow.attempt == attempt, flow.phase == .provider, let sandbox else { throw Auth34Failure.conflict }
        let session = try Auth34SDKFixture.session(subject: owner.subject, generation: UUID())
        let script = Auth34SDKScript([.exchange(session)])
        let client = try Auth34SDKFixture.client(storage: sandbox, script: script)
        let nonce = UUID().uuidString
        let credential = NativeIdentityCredential(
            provider: provider, idToken: UUID().uuidString, returnedState: UUID().uuidString, rawNonce: nonce
        )
        let result = try await SupabaseAuthenticationGateway.exchangeSession(
            client, credential: credential, nonce: nonce
        )
        try SupabaseOAuthSessionService.verifyProvisional(result, in: client)
        guard flow.attempt == attempt, self.sandbox === sandbox,
              result == session, !Task.isCancelled else { throw Auth34Failure.conflict }
        try flow.returned(attempt, project: owner.project, session: session)
        try flow.inspect(attempt, evidence: .existing(owner))
    }

    func cancel(_ attempt: UUID) throws {
        guard flow.attempt == attempt else { throw Auth34Failure.conflict }
        flow.exit(.cancel, id: attempt)
    }

    func accept(_ attempt: UUID) throws -> InstallationPresentation {
        try flow.consent(attempt)
        try finish(attempt)
        return try projection()
    }

    private func finish(_ attempt: UUID) throws {
        for _ in 0 ..< 8 where flow.phase != .published {
            try flow.advance(attempt)
        }
        guard flow.phase == .published else { throw Auth34Failure.busy }
    }

    private func projection() throws -> InstallationPresentation {
        guard let ticket = flow.worker, flow.isCurrent(ticket) else { throw Auth34Failure.denied }
        let snapshot = try ticket.coordinator.shellSnapshot(ticket.lease)
        guard flow.isCurrent(ticket) else { throw Auth34Failure.conflict }
        let intent = try verifiedIntent(ticket.generation)
        if let exports = journal.exportDrain as? Auth43Exports {
            try exports.register(intent: intent, ticket: ticket, flow: flow)
        }
        try journal.deviceEffects.open(Auth42Owner(intent))
        try journal.deviceEffects.media.seed(snapshot.clips, owner: Auth42Owner(intent), bytes: snapshot.media)
        return .owner(ticket.generation, snapshot.profile, snapshot.history, snapshot.clips)
    }

    private func verifiedIntent(_ generation: UUID) throws -> Auth34Intent {
        guard permits(generation), case let .presented(intent) = try journal.read(),
              intent.stamp.generation == generation,
              intent.mapping.binding.principal == intent.stamp.principal else { throw Auth34Failure.denied }
        return intent
    }

    var afterWrite: Auth34SDKGate?
    var afterFinish: Auth34SDKGate?

    func export(_ generation: UUID) async throws -> InstallationShare? {
        let intent = try verifiedIntent(generation)
        guard let ticket = flow.worker, let exports = journal.exportDrain as? Auth43Exports else {
            throw Auth34Failure.denied
        }
        let request = try exports.start(ticket: ticket, flow: flow)
        let artifact: ExportArtifact
        do {
            artifact = try exports.write(request, ticket: ticket, flow: flow)
            try await afterWrite?.park()
        } catch {
            _ = try exports.finish(request, ticket: ticket, flow: flow, artifact: nil)
            throw error
        }
        guard try exports.finish(request, ticket: ticket, flow: flow, artifact: artifact) != nil else { return nil }
        try await afterFinish?.park()
        guard try verifiedIntent(generation) == intent, journal.exportDrain === exports else { return nil }
        _ = try exports.share(request, ticket: ticket, flow: flow, artifact: artifact)
        return InstallationShare(deliver: { [weak self, flow] in
            guard self?.journal.exportDrain === exports else { return nil }
            return try? exports.share(request, ticket: ticket, flow: flow, artifact: artifact)
        }, remove: { [weak self, flow] in
            guard self?.journal.exportDrain === exports else { throw Auth34Failure.denied }
            try exports.remove(request, ticket: ticket, flow: flow, artifact: artifact)
        })
    }

    func media(_ command: InstallationAudioCommand, generation: UUID) throws -> InstallationAudioState {
        let intent = try verifiedIntent(generation)
        let owner = Auth42Owner(intent)
        guard journal.deviceEffects.active == owner else { throw Auth34Failure.denied }
        return try journal.deviceEffects.media.apply(command, owner: owner, profile: intent.mapping.binding.profile)
    }

    func schedules(_ generation: UUID) throws -> [AlarmSchedule] {
        try journal.deviceEffects.schedules.saved(Auth42Owner(verifiedIntent(generation)))
    }

    func persist(_ schedules: [AlarmSchedule], generation: UUID) throws {
        let intent = try verifiedIntent(generation)
        guard schedules.allSatisfy({ $0.profileID == intent.mapping.binding.profile }) else {
            throw Auth34Failure.conflict
        }
        try journal.deviceEffects.persist(schedules, owner: Auth42Owner(intent))
    }

    func reconcile(_ generation: UUID) throws {
        try journal.deviceEffects.reconcile(Auth42Owner(verifiedIntent(generation)))
    }

    func sleep(_ command: InstallationSleepCommand, generation: UUID) -> InstallationSleepState? {
        guard let intent = try? verifiedIntent(generation) else { return nil }
        return journal.deviceEffects.surfaces.apply(command, owner: Auth42Owner(intent))
    }

    func preferences(_ command: InstallationPreferenceCommand, generation: UUID) -> Bool {
        guard let intent = try? verifiedIntent(generation) else { return false }
        return journal.deviceEffects.preferences.apply(command, owner: Auth42Owner(intent))
    }

    func deliver(_ request: Auth42Surfaces.Handle, to model: AppModel, now: Date) -> Bool {
        guard model.permitsPresentation, let generation = model.installationGeneration,
              let intent = try? verifiedIntent(generation), Auth42Owner(intent) == request.owner,
              let state = journal.deviceEffects.surfaces.deliver(request, now: now) else { return false }
        model.reflectInstallationSleep(state)
        return true
    }

    func permits(_ generation: UUID) -> Bool {
        guard let ticket = flow.worker, ticket.generation == generation else { return false }
        return flow.isCurrent(ticket)
    }

    func withdraw(_ generation: UUID) throws -> UUID {
        guard flow.worker?.generation == generation, case let .presented(intent) = try journal.read(),
              intent.stamp.generation == generation else { throw Auth34Failure.conflict }
        try flow.startClosing()
        return intent.operation
    }

    func resumeCleanup(_ operation: UUID) throws {
        for _ in 0 ..< 16 where flow.phase == .closing {
            try flow.closeStep(matching: operation)
        }
        try flow.verifyChooser()
    }
}
