import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class ColdLaunchTests: XCTestCase {
    // MARK: - IntegratedPhase1Store resume returns quickly even when sync hangs

    func testResumeReturnsWithoutWaitingOnSync() async throws {
        let hangingGateway = ScriptedRemoteMutationGateway(.suspend)
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: "test-fast-resume-\(UUID().uuidString)"),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: hangingGateway
        )
        let session = Phase1BFixture.session()

        let start = CFAbsoluteTimeGetCurrent()
        let snapshot = try await store.resume(session: session)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertEqual(snapshot.profile.accountUserID, session.userID)
        XCTAssertLessThan(elapsed, 5.0, "resume must return within 5 s even when sync hangs")
    }

    func testResumeThrowsWrongAccountSynchronously() async throws {
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: "test-wrong-acct-\(UUID().uuidString)"),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: ScriptedRemoteMutationGateway(.acknowledge)
        )
        let sessionA = Phase1BFixture.session(userID: Phase1BFixture.userID)
        _ = try await store.resume(session: sessionA)

        let otherUserID = UUID()
        let sessionB = AuthenticationSessionMaterial(
            userID: otherUserID,
            provider: .apple,
            accessToken: "other-access",
            refreshToken: "other-refresh",
            expiresAt: Date().addingTimeInterval(3600)
        )
        do {
            _ = try await store.resume(session: sessionB)
            XCTFail("Expected wrongAccount error")
        } catch let error as AuthenticationError {
            XCTAssertEqual(error, .wrongAccount)
        }
    }

    // MARK: - AppModel.activate transitions to .home without awaiting slow sync

    @MainActor
    func testActivateTransitionsToHomeWithoutSlowSync() async {
        let hangingGateway = ScriptedRemoteMutationGateway(.suspend)
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: "test-fast-activate-\(UUID().uuidString)"),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: hangingGateway
        )
        let session = Phase1BFixture.session()
        // Seed the store so there's a valid profile
        _ = try? await store.resume(session: session)

        let authService = ScriptedOAuthSessionService(
            restoreResult: .fresh(session)
        )
        let model = makeTestAppModel(authService: authService, store: store)
        model.activate()

        await waitForAppModel {
            model.launchDestination == LaunchDestination.home
                || model.launchDestination == LaunchDestination.question(.episodeFrequency)
        }

        XCTAssertNotEqual(model.launchDestination, LaunchDestination.loading)
        XCTAssertNotNil(model.profileID)
    }

    @MainActor
    func testActivateKeychainFailureLandsOnRecoverableErrorWithoutSigningOut() async {
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: "test-keychain-lock-\(UUID().uuidString)"),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: ScriptedRemoteMutationGateway(.acknowledge)
        )
        let authService = ScriptedOAuthSessionService(
            restoreError: AuthenticationError.keychainFailure
        )
        let model = makeTestAppModel(authService: authService, store: store)
        model.activate()

        await waitForAppModel {
            model.launchDestination == LaunchDestination.recoverableError
        }

        XCTAssertEqual(model.launchDestination, .recoverableError)
        XCTAssertNotEqual(model.launchDestination, .authentication)
        XCTAssertNotEqual(model.accountAccessState, .expired)
        XCTAssertEqual(
            model.feedbackMessage,
            "Your protected session is temporarily locked. Unlock your device and tap Try again."
        )
    }
}
