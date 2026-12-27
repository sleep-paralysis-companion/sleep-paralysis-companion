import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-0-1 Task 6: incident-specific controls for a Google-A-first account.
///
/// The original AUTH-0 tests seed Apple A almost everywhere, while the
/// reported incident involved Google A followed by repeated Apple and
/// Google exchanges with no apparent access. The tests below repeat the
/// load-bearing transitions with Google A first: same-provider recovery,
/// cross-provider rejection in both directions, cancellation followed by
/// recovery, rejection followed by recovery, and partial-onboarding resume.
///
/// These use the existing provider abstraction and therefore prove routing
/// and ownership behavior only. They do not prove anything about the real
/// Google account chooser or Apple authorization sheets.
final class Auth01GoogleIncidentTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    private func sdkSession(userID: UUID, provider: AuthenticationProvider) throws -> Session {
        let isA = userID == userA
        return try Auth01Markers.sdkSession(
            userID: userID,
            provider: provider,
            accessMarker: isA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: isA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
    }

    @MainActor
    private func onboardGoogleA(
        authenticator: ScriptedSupabaseOAuthAuthenticator
    ) async throws -> Auth01RejectFlow {
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let sessionA = AuthenticationSessionMaterial(
            userID: userA,
            provider: .google,
            accessToken: Auth01Markers.accessA,
            refreshToken: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let snapshot = try await harness.store.resume(session: sessionA)
        try await auth01CompleteOnboarding(harness: harness, profileID: snapshot.profile.id, userID: userA)
        try await harness.store.saveCheckIn(auth01Sentinel(profileID: snapshot.profile.id), userID: userA)

        let stagedOnboard = try sdkSession(userID: userA, provider: .google)
        try mirrorAuth01SDKSession(stagedOnboard, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        authenticator.setBehavior(.success(stagedOnboard))
        let model = makeTestAppModel(authService: harness.service, store: harness.store)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        model.signOut()
        await waitForAppModel { model.launchDestination == .authentication }
        return Auth01RejectFlow(harness: harness, profileID: snapshot.profile.id, model: model)
    }

    /// Google A followed by Google A recovers Home with the sentinel and
    /// the original profile.
    @MainActor
    func testGoogleAThenGoogleARecoversHome() async throws {
        let authenticator = ScriptedSupabaseOAuthAuthenticator(
            behavior: .failure(AuthenticationError.cancelled)
        )
        let flow = try await onboardGoogleA(authenticator: authenticator)
        let model = flow.model
        let profileID = flow.profileID

        let stagedRecover = try sdkSession(userID: userA, provider: .google)
        try mirrorAuth01SDKSession(
            stagedRecover,
            storage: flow.harness.sdkStorage,
            storageKey: flow.harness.sdkStorageKey
        )
        authenticator.setBehavior(.success(stagedRecover))
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertEqual(model.accountAccessState, .signedInMatching)
        XCTAssertEqual(model.profileID, profileID)
        XCTAssertEqual(model.userID, userA)
        XCTAssertTrue(model.checkIns.contains { $0.note == "auth01-sentinel" })
    }

    /// Google A followed by Google B is rejected without exposing A content.
    @MainActor
    func testGoogleAThenGoogleBIsRejectedWithoutExposure() async throws {
        let authenticator = ScriptedSupabaseOAuthAuthenticator(
            behavior: .failure(AuthenticationError.cancelled)
        )
        let flow = try await onboardGoogleA(authenticator: authenticator)
        let harness = flow.harness
        let model = flow.model
        let profileID = flow.profileID

        let stagedReject = try sdkSession(userID: userB, provider: .google)
        try mirrorAuth01SDKSession(stagedReject, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        authenticator.setBehavior(.success(stagedReject))
        model.signIn(provider: .google)
        await waitForAppModel { model.accountAccessState == .wrongAccount }

        XCTAssertEqual(model.launchDestination, .authentication)
        XCTAssertNil(model.profileID)
        XCTAssertTrue(model.checkIns.isEmpty)
        let database = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let currentProfile = try await database.profile(id: profileID)
        XCTAssertEqual(currentProfile?.accountUserID, userA)
        let visibleToB = try await database.profileVisibleToSignedInUser(profileID: profileID, userID: userB)
        XCTAssertNil(visibleToB)
    }

    /// Google A followed by Apple B is rejected without exposing A content.
    @MainActor
    func testGoogleAThenAppleBIsRejectedWithoutExposure() async throws {
        let authenticator = ScriptedSupabaseOAuthAuthenticator(
            behavior: .failure(AuthenticationError.cancelled)
        )
        let flow = try await onboardGoogleA(authenticator: authenticator)
        let harness = flow.harness
        let model = flow.model
        let profileID = flow.profileID

        let stagedRejectApple = try sdkSession(userID: userB, provider: .apple)
        try mirrorAuth01SDKSession(stagedRejectApple, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        authenticator.setBehavior(.success(stagedRejectApple))
        model.signIn(provider: .apple)
        await waitForAppModel { model.accountAccessState == .wrongAccount }

        XCTAssertEqual(model.launchDestination, .authentication)
        XCTAssertNil(model.profileID)
        XCTAssertTrue(model.checkIns.isEmpty)
        let database = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let currentProfile = try await database.profile(id: profileID)
        XCTAssertEqual(currentProfile?.accountUserID, userA)
        let visibleToB = try await database.profileVisibleToSignedInUser(profileID: profileID, userID: userB)
        XCTAssertNil(visibleToB)
    }

    /// A cancelled Google attempt followed by Google A still recovers Home.
    @MainActor
    func testCancelledGoogleFollowedByGoogleARecovers() async throws {
        let authenticator = ScriptedSupabaseOAuthAuthenticator(
            behavior: .failure(AuthenticationError.cancelled)
        )
        let flow = try await onboardGoogleA(authenticator: authenticator)
        let model = flow.model
        let profileID = flow.profileID

        authenticator.setBehavior(.failure(CancellationError()))
        model.signIn(provider: .google)
        await waitForAppModel { model.authenticationState == .cancelled }
        XCTAssertEqual(model.launchDestination, .authentication)

        let stagedRetry = try sdkSession(userID: userA, provider: .google)
        try mirrorAuth01SDKSession(
            stagedRetry,
            storage: flow.harness.sdkStorage,
            storageKey: flow.harness.sdkStorageKey
        )
        authenticator.setBehavior(.success(stagedRetry))
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertEqual(model.accountAccessState, .signedInMatching)
        XCTAssertEqual(model.profileID, profileID)
    }

    /// A rejected Google B followed by Google A recovers Home with the
    /// sentinel intact.
    @MainActor
    func testRejectedGoogleBThenGoogleARecovers() async throws {
        let authenticator = ScriptedSupabaseOAuthAuthenticator(
            behavior: .failure(AuthenticationError.cancelled)
        )
        let flow = try await onboardGoogleA(authenticator: authenticator)
        let model = flow.model
        let profileID = flow.profileID

        let stagedRejectThenRecover = try sdkSession(userID: userB, provider: .google)
        try mirrorAuth01SDKSession(
            stagedRejectThenRecover,
            storage: flow.harness.sdkStorage,
            storageKey: flow.harness.sdkStorageKey
        )
        authenticator.setBehavior(.success(stagedRejectThenRecover))
        model.signIn(provider: .google)
        await waitForAppModel { model.accountAccessState == .wrongAccount }

        let stagedFinalRecover = try sdkSession(userID: userA, provider: .google)
        try mirrorAuth01SDKSession(
            stagedFinalRecover,
            storage: flow.harness.sdkStorage,
            storageKey: flow.harness.sdkStorageKey
        )
        authenticator.setBehavior(.success(stagedFinalRecover))
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertEqual(model.accountAccessState, .signedInMatching)
        XCTAssertEqual(model.profileID, profileID)
        XCTAssertTrue(model.checkIns.contains { $0.note == "auth01-sentinel" })
    }

    /// Partial Google-A onboarding (frequency answered only) resumes at the
    /// feeling question and manufactures no persona.
    @MainActor
    func testPartialGoogleAOnboardingResumesAtFeelingQuestion() async throws {
        let authenticator = ScriptedSupabaseOAuthAuthenticator(
            behavior: .failure(AuthenticationError.cancelled)
        )
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let sessionA = AuthenticationSessionMaterial(
            userID: userA,
            provider: .google,
            accessToken: Auth01Markers.accessA,
            refreshToken: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let snapshot = try await harness.store.resume(session: sessionA)
        try await harness.store.saveDraft(QuestionnaireDraft(
            id: UUID(),
            profileID: snapshot.profile.id,
            accountUserID: userA,
            episodeFrequency: .weekly,
            postEpisodeFeeling: nil,
            calmingPersonContext: nil,
            createdAt: fixedNow,
            updatedAt: fixedNow
        ))

        let stagedPartial = try sdkSession(userID: userA, provider: .google)
        try mirrorAuth01SDKSession(stagedPartial, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        authenticator.setBehavior(.success(stagedPartial))
        let model = makeTestAppModel(authService: harness.service, store: harness.store)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .question(.postEpisodeFeeling) }

        XCTAssertEqual(model.accountAccessState, .signedInMatching)
        XCTAssertNil(model.persona)
        XCTAssertEqual(model.questionnaireDraft?.episodeFrequency, .weekly)
        XCTAssertNil(model.questionnaireDraft?.postEpisodeFeeling)
    }
}
