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
            if ProcessInfo.processInfo.environment["SPC_UI_TEST_PREMIUM_ACTIVE"] == "1" {
                subscriptionService = MockSubscriptionService(initialStatus: .active)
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

        return AppModel(
            environment: environment,
            accessPolicy: AccessPolicy(),
            store: store,
            authentication: authentication,
            subscriptionService: subscriptionService,
            accountDeletionGateway: accountDeletionGateway,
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
