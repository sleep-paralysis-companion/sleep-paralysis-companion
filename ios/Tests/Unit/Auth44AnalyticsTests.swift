import Foundation
@testable import SleepParalysisCompanion
import XCTest

@MainActor
final class Auth44AnalyticsTests: XCTestCase {
    private func select(
        _ principal: Auth32Principal,
        _ source: Auth41Installation,
        _ shell: InstallationSession
    ) async throws -> AppModel {
        try XCTUnwrap(shell.current).signIn(provider: .google)
        let attempt = try XCTUnwrap(shell.pending)
        try await source.returned(attempt, owner: principal)
        shell.resolve(attempt, accepting: true)
        let model = try XCTUnwrap(shell.current)
        XCTAssertTrue(model.permitsPresentation && model.userID == principal.subject)
        return model
    }

    func testIdentityRebindsOnlyOnVerifiedPublicationAndRetiredModelCannotResetSuccessor() async throws {
        let spy = SpyUsageAnalyticsRecorder()
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = InstallationSession.isolated(authority: source) {
            makeTestAppModel(isolatedPresentation: true, analytics: spy)
        }
        shell.launch()

        // Chooser / unverified launch never identifies.
        XCTAssertTrue(spy.identifiedUserIDs.isEmpty)
        shell.current?.presentPaywall(source: "pre_auth")
        XCTAssertTrue(spy.events.isEmpty)

        // Cancelled attempt never identifies.
        let chooser = try XCTUnwrap(shell.current)
        chooser.signIn(provider: .google)
        let cancelled = try XCTUnwrap(shell.pending)
        shell.resolve(cancelled, accepting: false)
        XCTAssertTrue(spy.identifiedUserIDs.isEmpty)

        // Verified publication of A identifies A once.
        let modelA = try await select(rig.first, source, shell)
        XCTAssertEqual(spy.identifiedUserIDs, [rig.first.subject])
        modelA.presentPaywall(source: "manual")
        XCTAssertEqual(spy.events.count, 1)

        // Sign-out resets identity to nil before B publishes.
        modelA.signOut()
        XCTAssertEqual(spy.identifiedUserIDs, [rig.first.subject, nil])
        try shell.resume(XCTUnwrap(shell.closing))

        // Verified publication of B identifies B.
        let modelB = try await select(rig.second, source, shell)
        XCTAssertEqual(spy.identifiedUserIDs, [rig.first.subject, nil, rig.second.subject])

        // Retired model A cannot reset B's identity or emit events under B.
        modelA.retireInstallation()
        modelA.presentPaywall(source: "retired")
        modelA.startSleepSession()
        XCTAssertEqual(spy.identifiedUserIDs, [rig.first.subject, nil, rig.second.subject])
        XCTAssertEqual(spy.events.count, 1)

        // B's own events carry zero wellness content or personal references.
        modelB.presentPaywall(source: "gate_curated_audio")
        XCTAssertEqual(spy.events.count, 2)
        for event in spy.events {
            for (key, value) in event.parameters {
                XCTAssertFalse(["note", "present_state", "spc_outcome", "clip_id", "filename", "partner_phone"]
                    .contains(key))
                XCTAssertFalse(value.contains(Auth3Owner.clipID.uuidString))
                XCTAssertFalse(value.contains(rig.first.subject.uuidString))
                XCTAssertFalse(value.contains(rig.second.subject.uuidString))
            }
        }
    }

    func testQueuedEventsForAAreDiscardedOnSealAndNeverSentUnderB() {
        let analytics = Auth44Analytics()
        let root = UUID()
        let ownerA = Auth42Owner(root: root, store: 1, generation: UUID(), operation: UUID())
        let ownerB = Auth42Owner(root: root, store: 2, generation: UUID(), operation: UUID())

        analytics.activate(ownerA, subject: Auth3Owner.alpha.subject)
        XCTAssertTrue(analytics.enqueue(
            .alarmSaved,
            parameters: ["enabled": "true"],
            owner: ownerA,
            subject: Auth3Owner.alpha.subject
        ))
        XCTAssertEqual(analytics.pending.count, 1)

        // Sealing A discards queued events before B activates.
        analytics.seal(ownerA)
        XCTAssertTrue(analytics.pending.isEmpty)
        XCTAssertEqual(analytics.discarded, 1)
        XCTAssertEqual(analytics.history, [Auth3Owner.alpha.subject, nil])

        analytics.activate(ownerB, subject: Auth3Owner.beta.subject)
        XCTAssertFalse(analytics.enqueue(.appOpened, owner: ownerA, subject: Auth3Owner.alpha.subject))
        XCTAssertEqual(analytics.flush(owner: ownerA), 0)
        XCTAssertTrue(analytics.sent.isEmpty)

        XCTAssertTrue(analytics.enqueue(
            .paywallViewed,
            parameters: ["source": "manual"],
            owner: ownerB,
            subject: Auth3Owner.beta.subject
        ))
        XCTAssertEqual(analytics.flush(owner: ownerB), 1)
        XCTAssertEqual(analytics.sent.map(\.subject), [Auth3Owner.beta.subject])
        XCTAssertEqual(analytics.sent.map(\.owner), [ownerB])
    }

    func testObserverAndTaskLifetimesCancelOnModelReplacement() async throws {
        let service = MockSubscriptionService(initialStatus: .inactive)
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = InstallationSession.isolated(authority: source) {
            makeTestAppModel(isolatedPresentation: true, subscriptionService: service)
        }
        shell.launch()

        let modelA = try await select(rig.first, source, shell)
        weak let retiredRef: AppModel? = modelA
        modelA.signOut()
        try shell.resume(XCTUnwrap(shell.closing))
        let modelB = try await select(rig.second, source, shell)
        XCTAssertTrue(modelB.permitsPresentation)

        // After retirement, updates emitted by the service never mutate modelA.
        await service.setEntitlement(.active(
            tier: .monthly,
            expirationDate: Date().addingTimeInterval(86400 * 30),
            isInTrial: false,
            isAutoRenewOn: true
        ))
        await waitForAppModel { modelB.subscriptionEntitlement.isActive }
        XCTAssertFalse(retiredRef?.subscriptionEntitlement.isActive ?? true)
        XCTAssertTrue(retiredRef?.permitsPresentation == false)
    }
}
