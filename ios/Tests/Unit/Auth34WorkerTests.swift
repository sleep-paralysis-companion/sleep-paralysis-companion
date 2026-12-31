import Foundation
import GRDB
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// Simulates one successful mutation per exact frozen request, with a stable receipt on retry.
/// Rejected and unexpected operations never create a receipt.
final class Auth34WorkerReceipts: @unchecked Sendable {
    private let lock = NSLock()
    private var issued: (RemoteSettingsDTO, Data)?
    private var attempts = 0

    var sends: Int {
        lock.withLock { attempts }
    }

    var applied: Bool {
        lock.withLock { issued != nil }
    }

    func validate(_ request: URLRequest) throws -> RemoteSettingsDTO {
        lock.withLock { attempts += 1 }
        guard let data = request.httpBody,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = object["p_payload"] as? [String: Any],
              object["p_entity_type"] as? String == "settings",
              object["p_operation"] as? String == "upsert",
              let wire = Auth01ScriptedRPCFetch.decodeRequest(data),
              UUID(uuidString: wire.idempotencyKey) == Auth3Owner.clipID,
              UUID(uuidString: wire.entityID) == Phase1BFixture.profileID,
              wire.baseRevision == 0, wire.entityRevision == 1
        else { throw Auth32Error.ownership }
        let dto = try JSONDecoder().decode(
            RemoteSettingsDTO.self,
            from: JSONSerialization.data(withJSONObject: payload)
        )
        guard dto.ownerUserID == Auth3Owner.alpha.subject, dto.id == Phase1BFixture.profileID,
              dto.revision == 1, !dto.hapticsEnabled else { throw Auth32Error.ownership }
        return dto
    }

    func settle(_ dto: RemoteSettingsDTO, response: (Data, URLResponse)) throws -> (Data, URLResponse) {
        guard (response.1 as? HTTPURLResponse)?.statusCode == 200 else { return response }
        return try lock.withLock {
            if let issued {
                guard issued.0 == dto else { throw Auth32Error.conflict }
                return (issued.1, response.1)
            }
            issued = (dto, response.0)
            return response
        }
    }
}

private enum Auth34WorkerStop: CaseIterable, Sendable {
    case resolved, beforeDispatch, afterDispatch, responded
    var sent: Bool {
        self == .afterDispatch || self == .responded
    }
}

private extension Auth34WorkerWire {
    func script(_ stop: Auth34WorkerStop? = nil, gate: Auth34SDKGate? = nil) -> Auth34WorkerTransport {
        Auth34WorkerTransport(
            client: client,
            gates: RemoteMutationRPCGates(
                willSend: {
                    if stop == .resolved {
                        try? await gate?.park()
                    }
                },
                didRespond: {
                    if stop == .responded {
                        try? await gate?.park()
                    }
                }
            ),
            beforeDispatch: {
                if stop == .beforeDispatch {
                    try await gate?.park()
                }
            },
            send: { request in
                let dto = try receipts.validate(request)
                let response = try await receipts.settle(dto, response: respond(request))
                if stop == .afterDispatch {
                    try await gate?.park()
                }
                return response
            }
        )
    }

    func verify(_ count: Int) {
        XCTAssertEqual(receipts.sends, count)
        XCTAssertEqual(receipts.applied, count > 0 && fetch.statusCode == 200)
        XCTAssertEqual(fetch.requestCount, count)
        XCTAssertTrue(fetch.kinds.allSatisfy { $0 == .expected })
        XCTAssertEqual(fetch.observedRequests.count, count)
        XCTAssertTrue(fetch.observedRequests.allSatisfy {
            UUID(uuidString: $0.entityID) == Phase1BFixture.profileID &&
                UUID(uuidString: $0.idempotencyKey) == Auth3Owner.clipID &&
                $0.baseRevision == 0 && $0.entityRevision == 1
        })
    }
}

final class Auth34WorkerTests: XCTestCase {
    private let operation = Auth3Owner.scheduleID

    private func verifySettlement(_ fixture: Auth33Fixture, reject: Bool) throws {
        var config = Configuration()
        config.readonly = true
        let queue = try DatabaseQueue(path: fixture.base.site(.alpha).url.path, configuration: config)
        defer { try? queue.close() }
        try queue.read { database in
            let matches = try Int.fetchOne(
                database,
                sql: """
                SELECT COUNT(*) FROM sync_operations WHERE id = ? AND idempotencyKey = ?
                AND state = ? AND attemptCount = 2 AND localRevision = 2 AND baseRevision = 0
                AND COALESCE(lastErrorCategory, '') = ?
                """,
                arguments: [
                    operation.uuidString, Auth3Owner.clipID.uuidString, reject ? "conflicted" : "synced",
                    reject ? "authorization" : "",
                ]
            )
            XCTAssertEqual(matches, 1)
            let receipts = try Int.fetchOne(database, sql: """
            SELECT COUNT(*) FROM entity_revisions WHERE entityType = 'settings'
            AND localRevision = 2 AND acknowledgedRemoteRevision = 1 AND lastRemoteMutationID IS NOT NULL
            """)
            XCTAssertEqual(receipts, reject ? 0 : 1)
        }
    }

    @MainActor
    func testPublishedOwnerAloneCanSettleExactFrozenRequest() async throws {
        for reject in [false, true] {
            let fixture = try await Auth33Fixture(self, history: nil)
            let wire = try Auth34WorkerWire(reject: reject)
            defer { wire.dispose() }
            let flow = try Auth34Flow(parent: fixture.base.parent, vault: Auth34Vault())
            defer { try? flow.shutdown() }
            let before = try fixture.base.observe(.alpha)
            let sibling = try fixture.base.observe(.beta)
            try flow.publish(fixture.base.principal(.alpha), session: XCTUnwrap(wire.client.auth.currentSession))
            let ticket = try XCTUnwrap(flow.worker)
            XCTAssertTrue(try fixture.base.observe(.alpha) == before)
            let result = await flow.replay(operation, ticket: ticket, transport: wire.script())
            XCTAssertEqual(result, reject ? .rejected : .acknowledged)
            let repeatResult = await flow.replay(operation, ticket: ticket, transport: wire.script())
            XCTAssertNil(repeatResult)
            wire.verify(1)
            try verifySettlement(fixture, reject: reject)
            let current = try fixture.base.observe(.alpha)
            XCTAssertTrue(current.tables["settings_outbound_requests"] == before.tables["settings_outbound_requests"])
            XCTAssertTrue(try fixture.base.observe(.beta) == sibling)
        }
    }

    @MainActor
    func testRotationAfterResolutionBeforeAndAfterDispatchAndOnBothResponses() async throws {
        for stop in Auth34WorkerStop.allCases {
            for reject in [false, true] {
                try await race(stop, reject: reject, returning: false)
            }
        }
    }

    @MainActor
    func testCollidingOwnerCannotReconcileAndReturningGenerationSuppressesBothOldResponses() async throws {
        for stop in [Auth34WorkerStop.beforeDispatch, .responded] {
            for reject in [false, true] {
                try await race(stop, reject: reject, returning: true)
            }
        }
    }

    @MainActor
    func testCancellationCleanupAndProtectedLossSealWorkerResponses() async throws {
        enum Interruption: CaseIterable { case cancel, cleanup, locked, replacement }
        for interruption in Interruption.allCases {
            let rig = try await Auth34Rig(self)
            let wire = try Auth34WorkerWire(reject: false)
            defer { wire.dispose() }
            let flow = rig.flow
            defer { try? flow.shutdown() }
            try flow.publish(rig.first, session: XCTUnwrap(wire.client.auth.currentSession))
            let ticket = try XCTUnwrap(flow.worker)
            let before = try rig.images()
            let gate = Auth34SDKGate()
            defer { gate.release() }
            let id = operation
            let pending = Task { await flow.replay(id, ticket: ticket, transport: wire.script(.responded, gate: gate)) }
            do {
                try await gate.waitForEntry()
                switch interruption {
                case .cancel: pending.cancel()
                case .cleanup: rig.slots.cleanupPending = true
                case .locked: rig.slots.locked = true
                case .replacement:
                    try flow.close()
                    try wire.install(.beta)
                    try flow.publish(rig.second, session: XCTUnwrap(wire.client.auth.currentSession))
                }
            } catch {
                gate.release()
                _ = await pending.value
                throw error
            }
            gate.release()
            let result = await pending.value
            XCTAssertNil(result)
            wire.verify(1)
            XCTAssertTrue(try rig.images() == before)
            switch interruption {
            case .cancel: XCTAssertTrue(flow.isCurrent(ticket))
            case .cleanup, .locked: flow.assertSealed()
            case .replacement: XCTAssertTrue(flow.worker?.principal == rig.second)
            }
        }
    }

    @MainActor
    private func race(_ stop: Auth34WorkerStop, reject: Bool, returning: Bool) async throws {
        let fixture = try await Auth33Fixture(self, history: nil)
        let wire = try Auth34WorkerWire(reject: reject)
        defer { wire.dispose() }
        let flow = try Auth34Flow(parent: fixture.base.parent, vault: Auth34Vault())
        defer { try? flow.shutdown() }
        let original = try XCTUnwrap(wire.client.auth.currentSession)
        try flow.publish(fixture.base.principal(.alpha), session: original)
        let ticket = try XCTUnwrap(flow.worker)
        let before = try fixture.base.observe(.alpha)
        let sibling = try fixture.base.observe(.beta)
        let gate = Auth34SDKGate()
        defer { gate.release() }
        let id = operation
        let pending = Task { await flow.replay(id, ticket: ticket, transport: wire.script(stop, gate: gate)) }
        do {
            try await gate.waitForEntry()
            let duplicate = await flow.replay(id, ticket: ticket, transport: wire.script())
            XCTAssertNil(duplicate)
            XCTAssertThrowsError(try ticket.coordinator.settingsWorker(lease: ticket.lease))
            if returning {
                try flow.close()
                try wire.install(.beta)
                try flow.publish(fixture.base.principal(.beta), session: XCTUnwrap(wire.client.auth.currentSession))
                let wrongOwner = await flow.replay(id, ticket: ticket, transport: wire.script())
                XCTAssertNil(wrongOwner)
                XCTAssertTrue(try fixture.base.observe(.alpha) == before)
                try flow.close()
                try wire.install(.alpha)
                try flow.publish(fixture.base.principal(.alpha), session: original)
                XCTAssertTrue(flow.worker?.generation != ticket.generation)
            } else {
                try wire.install(.alpha, rotated: true)
            }
        } catch {
            gate.release()
            _ = await pending.value
            throw error
        }
        gate.release()
        let stale = await pending.value
        XCTAssertNil(stale)
        wire.verify(stop.sent ? 1 : 0)
        XCTAssertTrue(try fixture.base.observe(.alpha) == before)
        XCTAssertTrue(try fixture.base.observe(.beta) == sibling)
        if returning {
            let fresh = try XCTUnwrap(flow.worker)
            let retry = await flow.replay(operation, ticket: fresh, transport: wire.script())
            XCTAssertEqual(retry, reject ? .rejected : .acknowledged)
            wire.verify(stop.sent ? 2 : 1)
            try verifySettlement(fixture, reject: reject)
            XCTAssertTrue(try fixture.base.observe(.beta) == sibling)
        }
    }
}
