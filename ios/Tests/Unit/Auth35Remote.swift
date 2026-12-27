import Foundation
@testable import SleepParalysisCompanion

/// Synthetic operation binding. Credential material is held separately by the adapter.
nonisolated struct Auth35RemoteScope: Equatable, Sendable {
    let request: UUID
    let user: UUID
    let provider: AuthenticationProvider
    let generation: UUID
}

/// An in-memory stand-in for protected receipt storage preserved across actor reconstruction.
/// It is deliberately not a shipping persistence implementation.
actor Auth35RemoteGateway: AccountDeletionGateway {
    enum Fault: Sendable {
        case none, reject, recoverable, lostReply, mismatchedResponse
    }

    private let scope: Auth35RemoteScope
    private let credential: String
    private let retryCapability = UUID().uuidString
    private var currentGeneration: UUID
    private var issued = false
    private var receipt: Auth35RemoteScope?
    private var inFlight = false
    private var sessionRetired = false
    private(set) var calls = 0
    private(set) var remoteExecutions = 0
    private(set) var sessionRetirements = 0
    private(set) var localRemovals = 0
    private var fault: Fault = .none
    private var failLocal = false
    var gate: Auth34SDKGate?

    init(scope: Auth35RemoteScope, credential: String) {
        self.scope = scope
        self.credential = credential
        currentGeneration = scope.generation
    }

    func configure(fault: Fault) {
        self.fault = fault
    }

    func configure(failLocal: Bool) {
        self.failLocal = failLocal
    }

    func configure(gate: Auth34SDKGate?) {
        self.gate = gate
    }

    func replaceGeneration() {
        currentGeneration = UUID()
    }

    func hasReceipt(_ expected: Auth35RemoteScope) -> Bool {
        receipt == expected && currentGeneration == expected.generation
    }

    func deleteAccount(requestID: UUID, accessToken: String, retryToken: String?) async throws -> String? {
        try Task.checkCancellation()
        calls += 1
        guard requestID == scope.request, accessToken == credential,
              currentGeneration == scope.generation, !inFlight,
              retryToken == nil || (issued && retryToken == retryCapability)
        else { throw AccountDeletionGatewayError.rejected }
        if receipt == scope {
            return nil
        }
        guard !issued || retryToken == retryCapability else { throw AccountDeletionGatewayError.rejected }
        inFlight = true
        defer { inFlight = false }
        if let gate {
            try await gate.park()
        }
        guard currentGeneration == scope.generation else { throw AccountDeletionGatewayError.rejected }
        try Task.checkCancellation()
        switch fault {
        case .reject, .mismatchedResponse:
            throw AccountDeletionGatewayError.rejected
        case .recoverable:
            issued = true
            throw AccountDeletionGatewayError.recoverable(retryToken: retryCapability)
        case .none, .lostReply:
            remoteExecutions += 1
            receipt = scope
            if fault == .lostReply {
                issued = true
                throw AccountDeletionGatewayError.recoverable(retryToken: retryCapability)
            }
            return nil
        }
    }

    func retireSession() throws {
        guard receipt == scope, currentGeneration == scope.generation else { throw DeletionError.wrongAccount }
        if !sessionRetired {
            sessionRetired = true
            sessionRetirements += 1
        }
    }

    func removeLocal() throws {
        guard receipt == scope, currentGeneration == scope.generation else { throw DeletionError.wrongAccount }
        if failLocal {
            throw DeletionError.localCleanupFailed
        }
        localRemovals += 1
    }
}

nonisolated struct Auth35RemoteSession: AccountDeletionSessionSigningOut {
    let gateway: Auth35RemoteGateway
    func signOut() async throws {
        try await gateway.retireSession()
    }
}

nonisolated struct Auth35RemoteLocal: LocalAccountDataRemoving {
    let gateway: Auth35RemoteGateway
    func deleteAllLocalData() async throws {
        try await gateway.removeLocal()
    }
}
