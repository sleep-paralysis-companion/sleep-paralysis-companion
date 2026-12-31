import Foundation
import Synchronization

@MainActor
enum AppCompositionRoot {
    static func makeModel() -> AppModel {
        let environment = AppEnvironment.compiled
        let catalogAudioConfiguration = CatalogAudioRemoteConfiguration.load(from: .main)
        let logger = ApplePrivacySafeLogger(subsystem: "app.sleepcompanion.spc")
        let namespace = ProcessInfo.processInfo.environment["SPC_LOCAL_STORE_NAMESPACE"] ?? "primary"
        let keychain = KeychainSessionStore(
            keychain: SystemKeychainClient(),
            service: SessionKeychainIdentity.service,
            identityAccount: SessionKeychainIdentity.identityAccount,
            legacyAccount: SessionKeychainIdentity.legacyAccount
        )

        let authentication: any OAuthSessionServicing
        let accountDeletionGateway: (any AccountDeletionGateway)?
        let remote: (any RemoteMutationGateway)?
        let disablesAuthentication = ProcessInfo.processInfo.environment[
            "SPC_DISABLE_AUTH_CONFIGURATION"
        ] == "1"
        #if DEBUG
            let uiTestUserID = ProcessInfo.processInfo.environment["SPC_UI_TEST_AUTHENTICATED_USER_ID"]
                .flatMap(UUID.init(uuidString:))
            if let authScenario = UITestAuthScenarioService.fromEnvironment(initialUserID: uiTestUserID) {
                authentication = authScenario
                accountDeletionGateway = nil
                remote = nil
            } else if let userID = uiTestUserID {
                authentication = UITestOAuthSessionService(userID: userID)
                accountDeletionGateway = nil
                remote = nil
            } else {
                if !disablesAuthentication,
                   let configuration = SupabasePublicConfiguration.load(from: .main)
                {
                    let authStorage = SupabaseKeychainLocalStorage(
                        keychain: SystemKeychainClient(),
                        service: SupabaseKeychainLocalStorage.service(
                            bundleIdentifier: Bundle.main.bundleIdentifier ?? "app.sleepcompanion.spc",
                            projectRef: configuration.projectRef
                        )
                    )
                    let client = configuration.makeClient(storage: authStorage)
                    authentication = SupabaseOAuthSessionService(
                        client: client,
                        sessionStore: keychain,
                        logger: logger
                    )
                    accountDeletionGateway = SupabaseAccountDeletionGateway(client: client)
                    remote = SupabaseRemoteMutationGateway(
                        client: client,
                        identifier: SystemIdentifierGenerator()
                    )
                } else {
                    authentication = UnavailableOAuthSessionService()
                    accountDeletionGateway = nil
                    remote = nil
                    logger.record(.configurationUnavailable, category: .configuration)
                }
            }
        #else
            if !disablesAuthentication,
               let configuration = SupabasePublicConfiguration.load(from: .main)
            {
                let authStorage = SupabaseKeychainLocalStorage(
                    keychain: SystemKeychainClient(),
                    service: SupabaseKeychainLocalStorage.service(
                        bundleIdentifier: Bundle.main.bundleIdentifier ?? "app.sleepcompanion.spc",
                        projectRef: configuration.projectRef
                    )
                )
                let client = configuration.makeClient(storage: authStorage)
                authentication = SupabaseOAuthSessionService(
                    client: client,
                    sessionStore: keychain,
                    logger: logger
                )
                accountDeletionGateway = SupabaseAccountDeletionGateway(client: client)
                remote = SupabaseRemoteMutationGateway(
                    client: client,
                    identifier: SystemIdentifierGenerator()
                )
            } else {
                authentication = UnavailableOAuthSessionService()
                accountDeletionGateway = nil
                remote = nil
                logger.record(.configurationUnavailable, category: .configuration)
            }
        #endif

        let store: IntegratedPhase1Store
        #if DEBUG
            if uiTestUserID != nil {
                store = IntegratedPhase1Store(
                    location: LocalStoreLocation(namespace: namespace),
                    protection: UITestProtectedFileApplicator(),
                    preferences: AccountBoundPreferencesStore(keychain: UITestKeychainClient()),
                    remote: nil
                )
            } else {
                store = IntegratedPhase1Store(
                    location: LocalStoreLocation(namespace: namespace),
                    remote: remote
                )
            }
        #else
            store = IntegratedPhase1Store(
                location: LocalStoreLocation(namespace: namespace),
                remote: remote
            )
        #endif

        let subscriptionService: any SubscriptionServiceProtocol
        #if DEBUG
            let processEnvironment = ProcessInfo.processInfo.environment
            if let fixture = processEnvironment["SPC_UI_TEST_SUBSCRIPTION_FIXTURE"],
               uiTestUserID != nil,
               let fixtureStatus = Self.subscriptionFixture(named: fixture)
            {
                subscriptionService = MockSubscriptionService(initialStatus: fixtureStatus)
            } else if let premium = processEnvironment["SPC_UI_TEST_PREMIUM_ACTIVE"],
                      premium == "1" || premium == "0"
            {
                subscriptionService = MockSubscriptionService(initialStatus: premium == "1" ? .active : .inactive)
            } else {
                subscriptionService = StoreKitSubscriptionService.live()
            }
        #else
            subscriptionService = StoreKitSubscriptionService.live()
        #endif

        let rawAPIKey = Bundle.main.object(forInfoDictionaryKey: "SPCPostHogAPIKey") as? String
        let rawHost = Bundle.main.object(forInfoDictionaryKey: "SPCPostHogHost") as? String
        let isTestingOrDisabled = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["SPC_UI_TEST_AUTHENTICATED_USER_ID"] != nil
            || disablesAuthentication

        let analytics = Self.makeUsageAnalyticsRecorder(
            rawAPIKey: rawAPIKey,
            rawHost: rawHost,
            isTestingOrDisabled: isTestingOrDisabled
        )

        var reminders = SleepReminderService()
        var wakeAlarms = WakeAlarmService()
        #if DEBUG && SPC_ENV_DEVELOPMENT && targetEnvironment(simulator)
            if let fixture = UITestMeReminderFixture.current {
                reminders = SleepReminderService(scheduler: fixture)
                wakeAlarms = WakeAlarmService(scheduler: UITestMeWakeAlarmScheduler())
            }
        #endif

        return AppModel(
            environment: environment,
            accessPolicy: AccessPolicy(),
            store: store,
            authentication: authentication,
            subscriptionService: subscriptionService,
            accountDeletionGateway: accountDeletionGateway,
            reminders: reminders,
            wakeAlarms: wakeAlarms,
            catalogAudioConfiguration: catalogAudioConfiguration,
            logger: logger,
            analytics: analytics
        )
    }

    static func makeUsageAnalyticsRecorder(
        rawAPIKey: String?,
        rawHost: String?,
        isTestingOrDisabled: Bool
    ) -> any UsageAnalyticsRecording {
        guard !isTestingOrDisabled,
              let trimmedKey = rawAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmedKey.isEmpty,
              !trimmedKey.hasPrefix("$"),
              trimmedKey != "phc_replace_with_project_token"
        else {
            return NoOpUsageAnalyticsRecorder()
        }

        let resolvedHost: String
        if let trimmedHost = rawHost?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedHost.isEmpty,
           !trimmedHost.hasPrefix("$")
        {
            guard let components = URLComponents(string: trimmedHost),
                  components.scheme?.lowercased() == "https",
                  let host = components.host,
                  !host.isEmpty
            else {
                return NoOpUsageAnalyticsRecorder()
            }
            resolvedHost = trimmedHost
        } else {
            resolvedHost = "https://us.i.posthog.com"
        }

        return PostHogUsageAnalyticsRecorder(apiKey: trimmedKey, host: resolvedHost)
    }

    #if DEBUG
        /// Authenticated UI journeys start with synthetic linked local data.
        /// Identity alone deliberately never requests this fixture.
        static func seedAuthenticatedUITestProfileIfRequested(in store: IntegratedPhase1Store) async throws {
            let env = ProcessInfo.processInfo.environment
            guard env["SPC_UI_TEST_SEED_LINKED_PROFILE"] == "1",
                  let namespace = env["SPC_LOCAL_STORE_NAMESPACE"],
                  namespace.count <= 64,
                  namespace.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                  UUID(uuidString: String(namespace.suffix(36))) != nil,
                  let userID = env["SPC_UI_TEST_AUTHENTICATED_USER_ID"].flatMap(UUID.init(uuidString:)),
                  try await store.savedAccountEntryHint() == .empty
            else { return }
            let provider = env["SPC_UI_TEST_AUTH_INITIAL_PROVIDER"]
                .flatMap(AuthenticationProvider.init(rawValue:)) ?? .apple
            _ = try await store.resume(session: AuthenticationSessionMaterial(
                userID: userID,
                provider: provider,
                accessToken: "ui-test-only",
                refreshToken: "ui-test-only",
                expiresAt: .distantFuture
            ))
        }

        private static func subscriptionFixture(named name: String) -> SubscriptionEntitlementStatus? {
            let now = Date()
            let fixtureDate = now.addingTimeInterval(30 * 86400)
            let purchaseDate = now.addingTimeInterval(-14 * 86400)
            return switch name {
            case "paid-annual-renewing":
                .active(tier: .annual, expirationDate: fixtureDate, isInTrial: false, isAutoRenewOn: true)
            case "paid-monthly-renewing":
                .active(tier: .monthly, expirationDate: fixtureDate, isInTrial: false, isAutoRenewOn: true)
            case "paid-monthly-cancelled":
                .active(tier: .monthly, expirationDate: fixtureDate, isInTrial: false, isAutoRenewOn: false)
            case "paid-monthly-unknown":
                .active(
                    tier: .monthly,
                    expirationDate: fixtureDate,
                    isInTrial: false,
                    isAutoRenewOn: true,
                    isAutoRenewStatusKnown: false
                )
            case "trial-enabled":
                .active(tier: .annual, expirationDate: fixtureDate, isInTrial: true, isAutoRenewOn: true)
            case "trial-cancelled":
                .active(tier: .annual, expirationDate: fixtureDate, isInTrial: true, isAutoRenewOn: false)
            case "trial-unknown":
                .active(
                    tier: .annual,
                    expirationDate: fixtureDate,
                    isInTrial: true,
                    isAutoRenewOn: true,
                    isAutoRenewStatusKnown: false
                )
            case "lifetime":
                .lifetime(purchaseDate: purchaseDate)
            case "free":
                .inactive
            default:
                entitlementCorrectionFixture(named: name, purchaseDate: purchaseDate)
            }
        }

        private static func entitlementCorrectionFixture(
            named name: String,
            purchaseDate fixtureDate: Date
        ) -> SubscriptionEntitlementStatus? {
            let now = Date()
            let grace = RecurringOwnership(
                tier: .annual,
                period: .grace,
                paidPeriodExpiration: now.addingTimeInterval(-86400),
                gracePeriodExpiration: now.addingTimeInterval(2 * 86400),
                nextRenewalDate: nil,
                willAutoRenew: true,
                isInTrial: false,
                originalPurchaseDate: nil,
                transactionID: nil
            )
            return switch name {
            case "billing-grace":
                SubscriptionEntitlementStatus(recurring: grace)
            case "billing-retry":
                EntitlementResolver.resolve([
                    .init(
                        tier: .annual,
                        transactionID: 1,
                        purchaseDate: now.addingTimeInterval(-86400),
                        originalPurchaseDate: now.addingTimeInterval(-86400),
                        paidPeriodExpiration: now.addingTimeInterval(-86400),
                        isIntroductoryTrial: false,
                        isRevoked: false,
                        renewal: .billingRetry
                    ),
                ], now: now)
            case "lifetime-annual":
                .lifetime(
                    purchaseDate: fixtureDate,
                    recurring: subscriptionFixture(named: "paid-annual-renewing")?.recurring
                )
            case "lifetime-monthly":
                .lifetime(
                    purchaseDate: fixtureDate,
                    recurring: subscriptionFixture(named: "paid-monthly-renewing")?.recurring
                )
            case "lifetime-canceled":
                .lifetime(
                    purchaseDate: fixtureDate,
                    recurring: subscriptionFixture(named: "paid-monthly-cancelled")?.recurring
                )
            case "lifetime-unknown":
                .lifetime(
                    purchaseDate: fixtureDate,
                    recurring: subscriptionFixture(named: "paid-monthly-unknown")?.recurring
                )
            default:
                nil
            }
        }
    #endif
}

#if DEBUG
    private nonisolated struct UITestProtectedFileApplicator: ProtectedFileApplying {
        func applyProtection(to url: URL, kind: ProtectedFileKind) throws {
            _ = url
            _ = kind
        }
    }

    private nonisolated struct UITestKeychainClient: KeychainClient {
        func read(service: String, account: String) throws -> Data? {
            _ = service
            _ = account
            return nil
        }

        func write(_ data: Data, service: String, account: String) throws {
            _ = data
            _ = service
            _ = account
        }

        func delete(service: String, account: String) throws {
            _ = service
            _ = account
        }
    }

    /// Release-excluded scripted authentication service for AUTH-2 UI journeys.
    /// Consumes a deterministic sequence of synthetic outcomes and optionally
    /// appends one line per `signIn` exchange to a temp file so tests can
    /// assert exact exchange counts without live OAuth or real credentials.
    actor UITestAuthScenarioService: OAuthSessionServicing {
        nonisolated let isConfigured = true
        private let initialUserID: UUID?
        private let initialProvider: AuthenticationProvider
        private let userB: UUID
        private var steps: [String]
        private let exchangeLogURL: URL?
        private let deletionStateURL: URL?
        private var deletionClearSteps: [String]
        private let deletionLogURL: URL?
        private var restoreExpired: Bool
        private var failNextRestoreKeychain: Bool
        private var failNextCleanupReadKeychain: Bool
        private var latestSDKOwner: UUID?
        private let ownerBox = Mutex<UUID?>(nil)

        static func fromEnvironment(initialUserID: UUID?) -> Self? {
            let env = ProcessInfo.processInfo.environment
            guard let scenario = env["SPC_UI_TEST_AUTH_SCENARIO"], !scenario.isEmpty else {
                return nil
            }
            let provider = env["SPC_UI_TEST_AUTH_INITIAL_PROVIDER"]
                .flatMap(AuthenticationProvider.init(rawValue:)) ?? .google
            let defaultUserB = UUID(
                uuid: (
                    0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB,
                    0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB
                )
            )
            let userB = env["SPC_UI_TEST_AUTH_USER_B"].flatMap(UUID.init(uuidString:)) ?? defaultUserB
            let rawSequence = env["SPC_UI_TEST_AUTH_SEQUENCE"] ?? ""
            let steps = rawSequence
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let logURL = env["SPC_UI_TEST_AUTH_EXCHANGE_LOG"].map { URL(filePath: $0) }
            let deletionStateURL = env["SPC_UI_TEST_DELETION_STATE_FILE"].map { URL(filePath: $0) }
            let rawDeletionSteps = env["SPC_UI_TEST_DELETION_CLEAR_SEQUENCE"] ?? ""
            let deletionClearSteps = rawDeletionSteps
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let deletionLogURL = env["SPC_UI_TEST_DELETION_LOG"].map { URL(filePath: $0) }
            let restoreExpired = scenario == "expired"
            let failNextRestoreKeychain = scenario == "locked_restore"
            let failNextCleanupReadKeychain = scenario == "locked_cleanup_read"
            return Self(
                initialUserID: scenario == "configured_sequence" ? nil : initialUserID,
                initialProvider: provider,
                userB: userB,
                steps: steps,
                exchangeLogURL: logURL,
                deletionStateURL: deletionStateURL,
                deletionClearSteps: deletionClearSteps,
                deletionLogURL: deletionLogURL,
                restoreExpired: restoreExpired,
                failNextRestoreKeychain: failNextRestoreKeychain,
                failNextCleanupReadKeychain: failNextCleanupReadKeychain
            )
        }

        private init(
            initialUserID: UUID?,
            initialProvider: AuthenticationProvider,
            userB: UUID,
            steps: [String],
            exchangeLogURL: URL?,
            deletionStateURL: URL?,
            deletionClearSteps: [String],
            deletionLogURL: URL?,
            restoreExpired: Bool,
            failNextRestoreKeychain: Bool,
            failNextCleanupReadKeychain: Bool
        ) {
            self.initialUserID = initialUserID
            self.initialProvider = initialProvider
            self.userB = userB
            self.steps = steps
            self.exchangeLogURL = exchangeLogURL
            self.deletionStateURL = deletionStateURL
            self.deletionClearSteps = deletionClearSteps
            self.deletionLogURL = deletionLogURL
            self.restoreExpired = restoreExpired
            self.failNextRestoreKeychain = failNextRestoreKeychain
            self.failNextCleanupReadKeychain = failNextCleanupReadKeychain
            latestSDKOwner = initialUserID
            ownerBox.withLock { $0 = initialUserID }
        }

        func restore() async throws -> SessionRestoreResult? {
            if failNextRestoreKeychain {
                failNextRestoreKeychain = false
                throw AuthenticationError.keychainFailure
            }
            if restoreExpired {
                restoreExpired = false
                throw AuthenticationError.expired
            }
            guard let initialUserID else { return nil }
            let material = AuthenticationSessionMaterial(
                userID: initialUserID,
                provider: initialProvider,
                accessToken: "ui-test-only",
                refreshToken: "ui-test-only",
                expiresAt: Date.distantFuture
            )
            return .fresh(material)
        }

        func signIn(provider: AuthenticationProvider) async throws -> AuthenticationSessionMaterial {
            appendExchangeLog(provider: provider)
            let raw = steps.isEmpty ? "cancel" : steps.removeFirst()
            var outcome = raw
            if raw.hasPrefix("delay:") {
                let parts = raw.split(separator: ":", maxSplits: 2).map(String.init)
                if parts.count == 3, let ms = UInt64(parts[1]) {
                    try? await Task.sleep(nanoseconds: ms * 1_000_000)
                    outcome = parts[2]
                }
            }
            switch outcome {
            case "user_a":
                let fallbackA = UUID(
                    uuid: (
                        0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA,
                        0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA
                    )
                )
                let id = initialUserID ?? fallbackA
                latestSDKOwner = id
                ownerBox.withLock { $0 = id }
                return AuthenticationSessionMaterial(
                    userID: id,
                    provider: provider,
                    accessToken: "ui-test-only",
                    refreshToken: "ui-test-only",
                    expiresAt: Date.distantFuture
                )
            case "user_b", "user_c", "sdk_conflict":
                let id = outcome == "user_c" ? UUID() : userB
                latestSDKOwner = outcome == "sdk_conflict" ? initialUserID : id
                let sdkOwner = latestSDKOwner
                ownerBox.withLock { $0 = sdkOwner }
                return AuthenticationSessionMaterial(
                    userID: id,
                    provider: provider,
                    accessToken: "ui-test-only",
                    refreshToken: "ui-test-only",
                    expiresAt: Date.distantFuture
                )
            case "offline":
                throw AuthenticationError.networkUnavailable
            case "rejected":
                throw AuthenticationError.serverRejected
            case "unavailable":
                throw AuthenticationError.externalProviderUnavailable
            case "keychain":
                throw AuthenticationError.keychainFailure
            default:
                throw AuthenticationError.cancelled
            }
        }

        func acceptSignIn(_: AuthenticationSessionMaterial) async throws {}
        func withdrawAcceptedSignInIfCurrentMatches(_: AuthenticationSessionMaterial) async throws {}
        nonisolated var currentSDKOwnerID: UUID? {
            ownerBox.withLock { $0 }
        }

        nonisolated func recordSignInSucceeded() {}

        func signOut() async throws {
            latestSDKOwner = nil
            ownerBox.withLock { $0 = nil }
        }

        func readDeletionCleanupState() async throws -> LocalDeletionCleanupRecord? {
            if failNextCleanupReadKeychain {
                failNextCleanupReadKeychain = false
                throw AuthenticationError.keychainFailure
            }
            guard let deletionStateURL,
                  let data = try? Data(contentsOf: deletionStateURL),
                  !data.isEmpty
            else { return nil }
            return try JSONDecoder().decode(LocalDeletionCleanupRecord.self, from: data)
        }

        func writeDeletionCleanupState(_ state: LocalDeletionCleanupRecord) async throws {
            guard let deletionStateURL else { return }
            let data = try JSONEncoder().encode(state)
            try data.write(to: deletionStateURL, options: .atomic)
        }

        func deleteDeletionCleanupState() async throws {
            guard let deletionStateURL else { return }
            try Data().write(to: deletionStateURL, options: .atomic)
        }

        func clearLocalSessionAfterDeletion(expectedUserID _: UUID) async throws {
            appendDeletionLog("clear")
            let raw = deletionClearSteps.isEmpty ? "succeed" : deletionClearSteps.removeFirst()
            var outcome = raw
            if raw.hasPrefix("delay:") {
                let parts = raw.split(separator: ":", maxSplits: 2).map(String.init)
                if parts.count == 3, let ms = UInt64(parts[1]) {
                    try? await Task.sleep(nanoseconds: ms * 1_000_000)
                    outcome = parts[2]
                }
            }
            switch outcome {
            case "fail":
                throw Phase1ActionError.persistenceFailed
            case "locked":
                throw AuthenticationError.keychainFailure
            case "conflict":
                throw AuthenticationError.wrongAccount
            default:
                latestSDKOwner = nil
                ownerBox.withLock { $0 = nil }
            }
        }

        func reauthenticateForDeletion() async throws -> ReauthenticatedSession {
            throw AuthenticationError.cancelled
        }

        private func appendDeletionLog(_ line: String) {
            guard let deletionLogURL else { return }
            let previous = (try? String(contentsOf: deletionLogURL, encoding: .utf8)) ?? ""
            try? (previous + line + "\n").write(
                to: deletionLogURL,
                atomically: true,
                encoding: .utf8
            )
        }

        private func appendExchangeLog(provider: AuthenticationProvider) {
            guard let exchangeLogURL else { return }
            let previous = (try? String(contentsOf: exchangeLogURL, encoding: .utf8)) ?? ""
            try? (previous + provider.rawValue + "\n").write(
                to: exchangeLogURL,
                atomically: true,
                encoding: .utf8
            )
        }
    }
#endif

#if DEBUG && SPC_ENV_DEVELOPMENT && targetEnvironment(simulator)
    nonisolated struct UITestMeReminderFixture: ReminderNotificationScheduling {
        private let directory: URL

        static var current: Self? {
            let environment = ProcessInfo.processInfo.environment
            guard let userID = environment["SPC_UI_TEST_AUTHENTICATED_USER_ID"],
                  UUID(uuidString: userID) != nil,
                  let path = environment["SPC_UI_TEST_ME_REMINDER_DIRECTORY"]
            else { return nil }
            return Self(directory: URL(filePath: path, directoryHint: .isDirectory))
        }

        func authorizationState() async -> ReminderAuthorizationState {
            let url = directory.appending(path: "authorization")
            let value = try? String(contentsOf: url, encoding: .utf8)
            return ReminderAuthorizationState(rawValue: value ?? "") ?? .unavailable
        }

        func requestAuthorization() async throws -> Bool {
            await authorizationState() == .authorized
        }

        func pendingIdentifiers() async -> [String] {
            []
        }

        func remove(identifiers _: [String]) async {}
        func add(_: SleepReminderPlan) async throws {}

        @MainActor
        func recordSettingsOpen(_ url: URL) throws {
            let log = directory.appending(path: "settings-opens")
            let previous: String
            do {
                previous = try String(contentsOf: log, encoding: .utf8)
            } catch CocoaError.fileReadNoSuchFile {
                previous = ""
            }
            try (previous + url.absoluteString + "\n").write(to: log, atomically: true, encoding: .utf8)
        }
    }
#endif
