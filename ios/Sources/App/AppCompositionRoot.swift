import Foundation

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
            if let userID = uiTestUserID {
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
