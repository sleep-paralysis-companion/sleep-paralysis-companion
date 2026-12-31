import Foundation
@testable import SleepParalysisCompanion
import StoreKit
import Supabase
import XCTest

private enum Auth51WaitError: Error, CustomStringConvertible {
    case timedOut(String)

    var description: String {
        switch self {
        case let .timedOut(message):
            message
        }
    }
}

private actor ScriptedSubscriptionService: SubscriptionServiceProtocol {
    private(set) var currentEntitlement: SubscriptionEntitlementStatus
    private(set) var availableProducts: [Product] = []

    var availableTiers: [SubscriptionProductTier] {
        SubscriptionProductTier.allCases
    }

    var subscriptionGroupID: String? {
        "auth51-group"
    }

    private var continuations: [UUID: AsyncStream<SubscriptionEntitlementStatus>.Continuation] = [:]
    private(set) var activeCount = 0
    private(set) var peakActiveCount = 0
    private(set) var totalSubscribeCount = 0
    private(set) var totalTerminationCount = 0

    private var pauseNextSubscribeFlag = false
    private var pausedSubscribeEntered = false
    private var subscribeEntryWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var pausedSubscribeReleaseWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var activeWaiters: [UUID: (target: Int, continuation: CheckedContinuation<Void, Error>)] = [:]
    private var terminationWaiters: [UUID: (target: Int, continuation: CheckedContinuation<Void, Error>)] = [:]

    private let yieldInitialOnSubscribe: Bool

    init(
        initialStatus: SubscriptionEntitlementStatus = .inactive,
        yieldInitialOnSubscribe: Bool = false
    ) {
        currentEntitlement = initialStatus
        self.yieldInitialOnSubscribe = yieldInitialOnSubscribe
    }

    var entitlementUpdates: AsyncStream<SubscriptionEntitlementStatus> {
        get async {
            if pauseNextSubscribeFlag {
                pauseNextSubscribeFlag = false
                pausedSubscribeEntered = true
                let entryWaiters = subscribeEntryWaiters.values
                subscribeEntryWaiters.removeAll()
                for waiter in entryWaiters {
                    waiter.resume()
                }
                await withCheckedContinuation { continuation in
                    pausedSubscribeReleaseWaiters[UUID()] = continuation
                }
            }
            return AsyncStream { continuation in
                let id = UUID()
                self.register(continuation, id: id)
                continuation.onTermination = { [weak self] _ in
                    Task { [weak self] in
                        await self?.unregister(id: id)
                    }
                }
                if self.yieldInitialOnSubscribe {
                    continuation.yield(self.currentEntitlement)
                }
            }
        }
    }

    private func register(_ continuation: AsyncStream<SubscriptionEntitlementStatus>.Continuation, id: UUID) {
        continuations[id] = continuation
        activeCount = continuations.count
        peakActiveCount = max(peakActiveCount, activeCount)
        totalSubscribeCount += 1
        resolveActiveWaiters()
    }

    private func unregister(id: UUID) {
        guard continuations.removeValue(forKey: id) != nil else { return }
        activeCount = continuations.count
        totalTerminationCount += 1
        resolveActiveWaiters()
        resolveTerminationWaiters()
    }

    private func resolveActiveWaiters() {
        let ready = activeWaiters.filter { $0.value.target == activeCount }
        for (id, entry) in ready {
            activeWaiters.removeValue(forKey: id)
            entry.continuation.resume()
        }
    }

    private func resolveTerminationWaiters() {
        let ready = terminationWaiters.filter { $0.value.target <= totalTerminationCount }
        for (id, entry) in ready {
            terminationWaiters.removeValue(forKey: id)
            entry.continuation.resume()
        }
    }

    func resetPeakActiveCount() {
        peakActiveCount = activeCount
    }

    func pauseNextSubscribe() {
        pauseNextSubscribeFlag = true
        pausedSubscribeEntered = false
    }

    func waitForPausedSubscribeEntry(timeoutSeconds: Double = 2.0) async throws {
        if pausedSubscribeEntered {
            return
        }
        let waiterID = UUID()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            await self?.timeoutSubscribeEntryWaiter(id: waiterID)
        }
        defer { timeoutTask.cancel() }
        var didEnter = false
        await withCheckedContinuation { continuation in
            if pausedSubscribeEntered {
                didEnter = true
                continuation.resume()
            } else {
                subscribeEntryWaiters[waiterID] = continuation
            }
        }
        if !didEnter, !pausedSubscribeEntered {
            throw Auth51WaitError.timedOut("Timed out waiting for paused entitlementUpdates subscription entry.")
        }
    }

    private func timeoutSubscribeEntryWaiter(id: UUID) {
        guard let waiter = subscribeEntryWaiters.removeValue(forKey: id) else { return }
        waiter.resume()
    }

    func releasePausedSubscribe() {
        let waiters = pausedSubscribeReleaseWaiters.values
        pausedSubscribeReleaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitForActiveCount(_ target: Int, timeoutSeconds: Double = 2.0) async throws {
        if activeCount == target {
            return
        }
        let waiterID = UUID()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            await self?.failActiveWaiter(id: waiterID, target: target)
        }
        defer { timeoutTask.cancel() }
        try await withCheckedThrowingContinuation { continuation in
            if activeCount == target {
                continuation.resume()
            } else {
                activeWaiters[waiterID] = (target: target, continuation: continuation)
            }
        }
    }

    private func failActiveWaiter(id: UUID, target: Int) {
        guard let entry = activeWaiters.removeValue(forKey: id) else { return }
        entry.continuation.resume(
            throwing: Auth51WaitError.timedOut(
                "Expected active entitlement observer count \(target), got \(activeCount) " +
                    "(subscribes: \(totalSubscribeCount), terminations: \(totalTerminationCount))."
            )
        )
    }

    func waitForTerminationCount(_ target: Int, timeoutSeconds: Double = 2.0) async throws {
        if totalTerminationCount >= target {
            return
        }
        let waiterID = UUID()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            await self?.failTerminationWaiter(id: waiterID, target: target)
        }
        defer { timeoutTask.cancel() }
        try await withCheckedThrowingContinuation { continuation in
            if totalTerminationCount >= target {
                continuation.resume()
            } else {
                terminationWaiters[waiterID] = (target: target, continuation: continuation)
            }
        }
    }

    private func failTerminationWaiter(id: UUID, target: Int) {
        guard let entry = terminationWaiters.removeValue(forKey: id) else { return }
        entry.continuation.resume(
            throwing: Auth51WaitError.timedOut(
                "Expected total terminations >= \(target), got \(totalTerminationCount) (active: \(activeCount))."
            )
        )
    }

    @discardableResult
    func broadcast(
        _ status: SubscriptionEntitlementStatus,
        updateCurrent: Bool = true
    ) -> Int {
        if updateCurrent {
            currentEntitlement = status
        }
        var delivered = 0
        for continuation in continuations.values {
            continuation.yield(status)
            delivered += 1
        }
        return delivered
    }

    func loadProducts() async throws -> [Product] {
        availableProducts
    }

    func product(for tier: SubscriptionProductTier) async throws -> Product {
        throw SubscriptionError.productNotFound(tier.productID)
    }

    func introOfferEligibility() async -> [SubscriptionProductTier: Bool] {
        [.monthly: false, .annual: false, .lifetime: false]
    }

    func purchase(_: Product) async throws -> PurchaseOutcome {
        .userCancelled
    }

    func purchase(_: ReviewedSubscriptionProduct) async throws -> PurchaseOutcome {
        .userCancelled
    }

    func purchase(tier _: SubscriptionProductTier) async throws -> PurchaseOutcome {
        .pending
    }

    func refreshEntitlements() async -> SubscriptionEntitlementStatus {
        currentEntitlement
    }

    func restorePurchases() async throws -> SubscriptionEntitlementStatus {
        currentEntitlement
    }

    func startTransactionListener() async {}
    func stopTransactionListener() async {}
}

@MainActor
final class Auth51SubscriptionListenerTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0x51, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )

    private func makeActiveAnnual() -> SubscriptionEntitlementStatus {
        .active(
            tier: .annual,
            expirationDate: fixedNow.addingTimeInterval(86400 * 365),
            isInTrial: false,
            isAutoRenewOn: true
        )
    }

    private func makeSessionA() -> AuthenticationSessionMaterial {
        AuthenticationSessionMaterial(
            userID: userA,
            provider: .google,
            accessToken: Auth01Markers.accessA,
            refreshToken: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
    }

    private func stageSDKSessionA(
        authenticator: Auth01GatedAuthenticator,
        harness: Auth01Harness
    ) throws {
        let sdkSession = try Auth01Markers.sdkSession(
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        try mirrorAuth01SDKSession(sdkSession, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        authenticator.stage(.success(sdkSession))
    }

    private func seedOnboardedSignedInA(
        harness: Auth01Harness
    ) async throws -> UUID {
        let sessionA = makeSessionA()
        let snapshot = try await harness.store.resume(session: sessionA)
        try await auth01CompleteOnboarding(
            harness: harness,
            profileID: snapshot.profile.id,
            userID: userA,
            now: fixedNow
        )
        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        let sdkSession = try Auth01Markers.sdkSession(
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        try mirrorAuth01SDKSession(sdkSession, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        return snapshot.profile.id
    }

    private func signOutA(
        model: AppModel,
        harness: Auth01Harness,
        service: ScriptedSubscriptionService
    ) async throws {
        let terminationsBefore = await service.totalTerminationCount
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        model.signOut()
        await waitForAppModel { model.launchDestination == .authentication }
        try await service.waitForTerminationCount(terminationsBefore + 1)
        let active = await service.activeCount
        XCTAssertEqual(active, 0)
    }

    func testLogoutThenSameRootLoginResubscribesAndAppliesRevokedStatus() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let service = ScriptedSubscriptionService(initialStatus: .inactive)
        addTeardownBlock {
            Task { await service.releasePausedSubscribe() }
        }
        _ = try await seedOnboardedSignedInA(harness: harness)

        let model = makeTestAppModel(
            isolatedPresentation: false,
            authService: harness.service,
            store: harness.store,
            subscriptionService: service
        )
        model.activate()
        await waitForAppModel { model.launchDestination == .home && model.userID == self.userA }
        try await service.waitForActiveCount(1)

        // 1. Deliver active status to the ordinary Home observer.
        let deliveredInitial = await service.broadcast(makeActiveAnnual())
        XCTAssertEqual(deliveredInitial, 1)
        await waitForAppModel { model.subscriptionEntitlement.isActive }
        XCTAssertTrue(model.checkAccess(for: .curatedAudio))
        XCTAssertTrue(model.checkAccess(for: .personalAudio))
        XCTAssertTrue(model.checkAccess(for: .checkInHistory))

        // 2. Sign-out clears ownership immediately. A stale callback cannot restore access or revoke the next user.
        try await signOutA(model: model, harness: harness, service: service)
        XCTAssertEqual(model.subscriptionEntitlement, .inactive)
        let staleDelivered = await service.broadcast(.revoked, updateCurrent: false)
        XCTAssertEqual(staleDelivered, 0)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.subscriptionEntitlement, .inactive)
        XCTAssertFalse(model.checkAccess(for: .personalAudio))

        // 3. Sign back in as A in the same root (no activate, no scene refresh, no Me/paywall).
        await service.resetPeakActiveCount()
        try stageSDKSessionA(authenticator: authenticator, harness: harness)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home && model.userID == self.userA }
        try await service.waitForActiveCount(1)
        let activeAfterReturn = await service.activeCount
        let peakAfterReturn = await service.peakActiveCount
        XCTAssertEqual(activeAfterReturn, 1)
        XCTAssertEqual(peakAfterReturn, 1)

        // Publish revoked status through the live stream while remaining on Home.
        let deliveredRevoked = await service.broadcast(.revoked)
        XCTAssertEqual(deliveredRevoked, 1)
        await waitForAppModel { model.subscriptionEntitlement.isRevoked }
        XCTAssertFalse(model.subscriptionEntitlement.isActive)
        XCTAssertFalse(model.checkAccess(for: .curatedAudio))
        XCTAssertFalse(model.checkAccess(for: .personalAudio))
        XCTAssertFalse(model.checkAccess(for: .checkInHistory))
        XCTAssertTrue(model.checkAccess(for: .emergencyGrounding))
        let finalActive = await service.activeCount
        XCTAssertEqual(finalActive, 1)
    }

    func testLogoutThenSameRootLoginResubscribesAndAppliesApprovedPendingEntitlement() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let service = ScriptedSubscriptionService(initialStatus: .inactive)
        addTeardownBlock {
            Task { await service.releasePausedSubscribe() }
        }
        _ = try await seedOnboardedSignedInA(harness: harness)

        let model = makeTestAppModel(
            isolatedPresentation: false,
            authService: harness.service,
            store: harness.store,
            subscriptionService: service
        )
        model.activate()
        await waitForAppModel { model.launchDestination == .home && model.userID == self.userA }
        try await service.waitForActiveCount(1)
        XCTAssertFalse(model.subscriptionEntitlement.isActive)
        XCTAssertFalse(model.checkAccess(for: .curatedAudio))

        // Sign out and confirm stale approval sent while signed out changes nothing.
        try await signOutA(model: model, harness: harness, service: service)
        let staleDelivered = await service.broadcast(makeActiveAnnual(), updateCurrent: false)
        XCTAssertEqual(staleDelivered, 0)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(model.subscriptionEntitlement.isActive)
        XCTAssertFalse(model.checkAccess(for: .curatedAudio))

        // Sign back in as A in the same root and simulate a pending approval awaiting stream delivery.
        await service.resetPeakActiveCount()
        try stageSDKSessionA(authenticator: authenticator, harness: harness)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home && model.userID == self.userA }
        model.purchasePendingMessage = "Your purchase is awaiting approval."
        try await service.waitForActiveCount(1)
        let activeAfterReturn = await service.activeCount
        let peakAfterReturn = await service.peakActiveCount
        XCTAssertEqual(activeAfterReturn, 1)
        XCTAssertEqual(peakAfterReturn, 1)

        // Deliver approved pending entitlement while staying on Home.
        let deliveredApproval = await service.broadcast(makeActiveAnnual())
        XCTAssertEqual(deliveredApproval, 1)
        await waitForAppModel { model.subscriptionEntitlement.isActive }
        XCTAssertEqual(model.subscriptionEntitlement.activeTier, .annual)
        XCTAssertNil(model.purchasePendingMessage)
        XCTAssertTrue(model.checkAccess(for: .curatedAudio))
        XCTAssertTrue(model.checkAccess(for: .personalAudio))
        XCTAssertTrue(model.checkAccess(for: .checkInHistory))
        let finalActive = await service.activeCount
        XCTAssertEqual(finalActive, 1)
    }

    func testThreeConsecutiveLogoutLoginCyclesMaintainSingleObserver() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let service = ScriptedSubscriptionService(initialStatus: .inactive)
        addTeardownBlock {
            Task { await service.releasePausedSubscribe() }
        }
        _ = try await seedOnboardedSignedInA(harness: harness)

        let model = makeTestAppModel(
            isolatedPresentation: false,
            authService: harness.service,
            store: harness.store,
            subscriptionService: service
        )
        model.activate()
        await waitForAppModel { model.launchDestination == .home && model.userID == self.userA }
        try await service.waitForActiveCount(1)
        _ = await service.broadcast(makeActiveAnnual())
        await waitForAppModel { model.subscriptionEntitlement.isActive }

        for cycle in 1 ... 3 {
            try await signOutA(model: model, harness: harness, service: service)
            await service.resetPeakActiveCount()
            try stageSDKSessionA(authenticator: authenticator, harness: harness)
            model.signIn(provider: .google)
            await waitForAppModel { model.launchDestination == .home && model.userID == self.userA }
            try await service.waitForActiveCount(1)
            let active = await service.activeCount
            let peak = await service.peakActiveCount
            XCTAssertEqual(active, 1, "Cycle \(cycle) must have exactly one active observer.")
            XCTAssertEqual(peak, 1, "Cycle \(cycle) must never register two concurrent observers.")

            if cycle.isMultiple(of: 2) {
                let delivered = await service.broadcast(makeActiveAnnual())
                XCTAssertEqual(delivered, 1, "Cycle \(cycle) active delivery must reach one observer.")
                await waitForAppModel { model.subscriptionEntitlement.isActive }
                XCTAssertTrue(model.checkAccess(for: .curatedAudio))
            } else {
                let delivered = await service.broadcast(.revoked)
                XCTAssertEqual(delivered, 1, "Cycle \(cycle) revoked delivery must reach one observer.")
                await waitForAppModel { model.subscriptionEntitlement.isRevoked }
                XCTAssertFalse(model.checkAccess(for: .curatedAudio))
            }
            let activeAfterDelivery = await service.activeCount
            let peakAfterDelivery = await service.peakActiveCount
            XCTAssertEqual(activeAfterDelivery, 1, "Cycle \(cycle) must keep exactly one active observer.")
            XCTAssertEqual(peakAfterDelivery, 1, "Cycle \(cycle) must never peak above one observer.")
        }
    }

    func testColdLaunchFreshModelObservesNormally() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let service = ScriptedSubscriptionService(initialStatus: .inactive)
        addTeardownBlock {
            Task { await service.releasePausedSubscribe() }
        }
        _ = try await seedOnboardedSignedInA(harness: harness)

        let model = makeTestAppModel(
            isolatedPresentation: false,
            authService: harness.service,
            store: harness.store,
            subscriptionService: service
        )
        model.activate()
        await waitForAppModel { model.launchDestination == .home && model.userID == self.userA }
        try await service.waitForActiveCount(1)

        let deliveredActive = await service.broadcast(makeActiveAnnual())
        XCTAssertEqual(deliveredActive, 1)
        await waitForAppModel { model.subscriptionEntitlement.isActive }
        XCTAssertTrue(model.checkAccess(for: .curatedAudio))

        let deliveredRevoked = await service.broadcast(.revoked)
        XCTAssertEqual(deliveredRevoked, 1)
        await waitForAppModel { model.subscriptionEntitlement.isRevoked }
        XCTAssertFalse(model.checkAccess(for: .curatedAudio))
        let active = await service.activeCount
        XCTAssertEqual(active, 1)
    }

    func testSupersededSubscribeCannotResurrectAfterSignOutAndSameRootReturn() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let service = ScriptedSubscriptionService(initialStatus: .inactive)
        addTeardownBlock {
            Task { await service.releasePausedSubscribe() }
        }
        _ = try await seedOnboardedSignedInA(harness: harness)

        let model = makeTestAppModel(
            isolatedPresentation: false,
            authService: harness.service,
            store: harness.store,
            subscriptionService: service
        )
        model.activate()
        await waitForAppModel { model.launchDestination == .home && model.userID == self.userA }
        try await service.waitForActiveCount(1)
        try await signOutA(model: model, harness: harness, service: service)

        // Pause the first returning publication's subscribe call, then sign out while suspended.
        let terminationsBeforePaused = await service.totalTerminationCount
        await service.pauseNextSubscribe()
        try stageSDKSessionA(authenticator: authenticator, harness: harness)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home && model.userID == self.userA }
        try await service.waitForPausedSubscribeEntry()

        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        model.signOut()
        await waitForAppModel { model.launchDestination == .authentication }

        // Sign back in as A with a live unpaused observer, then release the superseded subscribe.
        await service.resetPeakActiveCount()
        try stageSDKSessionA(authenticator: authenticator, harness: harness)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home && model.userID == self.userA }
        try await service.waitForActiveCount(1)

        await service.releasePausedSubscribe()
        // Wait for the superseded stream to register-and-terminate (or exit before registering).
        try await Task.sleep(for: .milliseconds(100))
        let terminationsAfterRelease = await service.totalTerminationCount
        let activeAfterRelease = await service.activeCount
        XCTAssertEqual(activeAfterRelease, 1)
        XCTAssertGreaterThanOrEqual(terminationsAfterRelease, terminationsBeforePaused)

        let delivered = await service.broadcast(makeActiveAnnual())
        XCTAssertEqual(delivered, 1)
        await waitForAppModel { model.subscriptionEntitlement.isActive }
        XCTAssertTrue(model.checkAccess(for: .curatedAudio))
    }
}
