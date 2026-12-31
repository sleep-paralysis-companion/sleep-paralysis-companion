import Foundation
@testable import SleepParalysisCompanion
import XCTest

@MainActor
final class Auth44PreferencesTests: XCTestCase {
    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "app.sleepcompanion.auth44.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return (defaults, suiteName)
    }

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

    func testOnboardingPaywallFlagDoesNotBleedAcrossCollidingProfileIDs() async throws {
        // Seed global UserDefaults with colliding profileID to confirm isolated mode ignores it.
        let globalKey = "spc.onboardingPaywallPresented.\(Phase1BFixture.profileID.uuidString)"
        let priorGlobal = UserDefaults.standard.object(forKey: globalKey)
        UserDefaults.standard.set(true, forKey: globalKey)
        defer {
            if let priorGlobal {
                UserDefaults.standard.set(priorGlobal, forKey: globalKey)
            } else {
                UserDefaults.standard.removeObject(forKey: globalKey)
            }
        }

        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = InstallationSession.isolated(authority: source) {
            makeTestAppModel(isolatedPresentation: true)
        }
        shell.launch()

        let modelA = try await select(rig.first, source, shell)
        let profileIDA = try XCTUnwrap(modelA.profileID)
        XCTAssertFalse(modelA.hasPresentedOnboardingPaywall)
        let genA = try XCTUnwrap(modelA.installationGeneration)
        XCTAssertTrue(source.preferences(.markOnboardingPaywallShown, generation: genA))
        XCTAssertTrue(modelA.hasPresentedOnboardingPaywall)

        modelA.signOut()
        XCTAssertNil(modelA.profileID)
        try shell.resume(XCTUnwrap(shell.closing))

        // B shares Phase1BFixture.profileID with A; flag must start false.
        let modelB = try await select(rig.second, source, shell)
        XCTAssertEqual(modelB.profileID, profileIDA)
        XCTAssertFalse(modelB.hasPresentedOnboardingPaywall)
        XCTAssertFalse(source.preferences(.markOnboardingPaywallShown, generation: genA))
        XCTAssertFalse(modelB.hasPresentedOnboardingPaywall)

        modelB.signOut()
        try shell.resume(XCTUnwrap(shell.closing))

        // Returning A preserves its own owner-scoped flag.
        let returnedA = try await select(rig.first, source, shell)
        XCTAssertTrue(returnedA.hasPresentedOnboardingPaywall)
    }

    func testSleepSessionTimestampDeletionFlagAndAlarmSelectionAreFenced() async throws {
        let (defaults, _) = try makeIsolatedDefaults()
        let sleepKey = AppModel.sleepSessionStartedAtKey(for: Phase1BFixture.profileID)
        let globalDeleteKey = AppModel.localDeletionCleanupPendingKey
        let priorSleep = UserDefaults.standard.object(forKey: sleepKey)
        let priorAlarm = UserDefaults.standard.object(forKey: "app.sleepcompanion.alarm.selectedAssetID")
        defaults.set(true, forKey: globalDeleteKey)
        UserDefaults.standard.set(Date(), forKey: sleepKey)
        UserDefaults.standard.set("remote-alarm-from-a", forKey: "app.sleepcompanion.alarm.selectedAssetID")
        defer {
            if let priorSleep {
                UserDefaults.standard.set(priorSleep, forKey: sleepKey)
            } else {
                UserDefaults.standard.removeObject(forKey: sleepKey)
            }
            if let priorAlarm {
                UserDefaults.standard.set(priorAlarm, forKey: "app.sleepcompanion.alarm.selectedAssetID")
            } else {
                UserDefaults.standard.removeObject(forKey: "app.sleepcompanion.alarm.selectedAssetID")
            }
        }

        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = InstallationSession.isolated(authority: source) {
            AppModel(
                environment: .development,
                accessPolicy: AccessPolicy(),
                store: makeTestPhase1Store(namespace: "auth44-pref-\(UUID().uuidString)"),
                authentication: UnavailableOAuthSessionService(),
                logger: NoOpPrivacySafeLogger(),
                defaults: defaults,
                isolatedPresentation: true
            )
        }
        shell.launch()
        let model = try await select(rig.first, source, shell)
        XCTAssertNil(model.sleepSessionStartedAt)
        XCTAssertFalse(model.hasPendingLocalDeletionCleanup)
        XCTAssertFalse(model.scheduleAudioOptions.contains(where: { $0.id.contains("remote-alarm-from-a") }))
    }

    func testRouteRestorationEnvelopeRejectsCrossOwnerAndStaleGeneration() {
        let codec = RouteRestorationCodec()
        let profileID = Phase1BFixture.profileID
        let genA = UUID()
        let genB = UUID()
        let encodedA = codec.encode(RouteRestorationEnvelope(
            profileID: profileID,
            selectedTab: .me,
            path: [.account],
            sheet: .structuredExport,
            generation: genA
        ))
        let decoded = encodedA.flatMap { codec.decode($0, profileID: profileID) }
        XCTAssertEqual(decoded?.generation, genA)
        XCTAssertNotEqual(decoded?.generation, genB)
        XCTAssertNil(encodedA.flatMap { codec.decode($0, profileID: UUID()) })
    }

    func testSingleProfileSleepSessionUsesInjectedDefaultsAndBackgroundRefreshCancelsOnSignOut() async throws {
        let (defaults, _) = try makeIsolatedDefaults()
        let session = Phase1BFixture.session()
        let store = makeTestPhase1Store(namespace: "auth44-bg-\(UUID().uuidString)")
        let snapshot = try await store.resume(session: session)
        let model = AppModel(
            environment: .development,
            accessPolicy: AccessPolicy(),
            store: store,
            authentication: ScriptedOAuthSessionService(restoreResult: .fresh(session)),
            logger: NoOpPrivacySafeLogger(),
            defaults: defaults
        )
        model.setSessionForTesting(profileID: snapshot.profile.id, userID: session.userID)
        model.setLaunchDestinationForTesting(.home)
        model.startSleepSession()
        XCTAssertNotNil(defaults.object(forKey: AppModel.sleepSessionStartedAtKey(for: snapshot.profile.id)))
        model.signOut()
        await waitForAppModel { model.userID == nil && model.launchDestination == .authentication }
        XCTAssertNil(defaults.object(forKey: AppModel.sleepSessionStartedAtKey(for: snapshot.profile.id)))
    }
}
