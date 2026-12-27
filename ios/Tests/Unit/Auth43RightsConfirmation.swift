import Foundation
@testable import SleepParalysisCompanion

/// Explicit synthetic confirmations are separate capabilities, scoped to one presented intent.
@MainActor
struct Auth43LocalConfirmation {
    private let ticket: Auth34Ticket
    private let intent: Auth34Intent
    private let request: UUID

    init(rig: Auth34Rig, ticket: Auth34Ticket, request: UUID) throws {
        guard rig.flow.isCurrent(ticket), case let .presented(intent) = try rig.journal.read(),
              intent.stamp.principal == ticket.principal, intent.stamp.generation == ticket.generation
        else { throw Auth34Failure.denied }
        self.ticket = ticket
        self.intent = intent
        self.request = request
    }

    func confirm(in rig: Auth34Rig) throws {
        guard rig.flow.isCurrent(ticket), try rig.journal.read() == .presented(intent) else {
            throw Auth34Failure.denied
        }
        // startRemoval performs retirementSnapshot and plan validation before sealing.
        try rig.flow.startRemoval(ticket, request: request, remote: false)
    }
}

@MainActor
struct Auth43RemoteConfirmation {
    private let ticket: Auth34Ticket
    private let intent: Auth34Intent
    let scope: Auth35RemoteScope
    let gateway: Auth35RemoteGateway
    private let coordinator: AccountDeletionCoordinator

    init(rig: Auth34Rig, ticket: Auth34Ticket, request: UUID) throws {
        guard rig.flow.isCurrent(ticket), case let .presented(intent) = try rig.journal.read(),
              intent.stamp.principal == ticket.principal, intent.stamp.generation == ticket.generation
        else { throw Auth34Failure.denied }
        self.ticket = ticket
        self.intent = intent
        scope = Auth35RemoteScope(
            request: request,
            user: ticket.principal.subject,
            provider: intent.stamp.provider == .google ? .google : .apple,
            generation: ticket.generation
        )
        gateway = Auth35RemoteGateway(scope: scope, credential: ticket.session.accessToken)
        let bridge = Auth35RemoteLocalBridge(gateway: gateway, scope: scope, rig: rig, intent: intent, ticket: ticket)
        coordinator = AccountDeletionCoordinator(
            remote: gateway,
            localDeletion: bridge,
            sessionSignOut: Auth35RemoteSession(gateway: gateway),
            identifier: FixedIdentifierGenerator(value: request),
            clock: FixedClock(value: Phase1BFixture.now)
        )
    }

    func confirm(
        in rig: Auth34Rig,
        session: AuthenticationSessionMaterial,
        proof: RecentReauthentication
    ) async throws {
        guard session.accessToken == ticket.session.accessToken, session.userID == scope.user,
              session.provider == scope.provider,
              proof.userID == scope.user, proof.provider == scope.provider else { throw Auth34Failure.denied }
        if rig.flow.phase == .published {
            guard rig.flow.isCurrent(ticket), try rig.journal.read() == .presented(intent),
                  rig.journal.removal != nil else { throw Auth34Failure.denied }
            let snapshot = try ticket.coordinator.retirementSnapshot(ticket.lease)
            guard snapshot.entries.contains(intent.mapping.binding) else { throw Auth34Failure.denied }
        } else {
            guard rig.flow.phase == .closing, rig.journal.plan?.intent == intent,
                  rig.journal.plan?.scope == .remote(scope.request) else { throw Auth34Failure.denied }
        }
        try await coordinator.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
    }
}
