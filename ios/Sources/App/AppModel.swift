import Foundation
import Network
import Observation
import SwiftUI
import UIKit
import UserNotifications

// AppModel is the single observable integration boundary for the active app shell.
// swiftlint:disable file_length

enum ScheduleSaveOutcome: Equatable {
    case idle
    case pending(scheduleID: UUID)
    case savedLocally(scheduleID: UUID, isEnabled: Bool)
    case failedLocally(scheduleID: UUID, message: String)
}

enum ScheduleWarningService: Equatable {
    case wakeAlarmCancellation
    case wakeAlarmScheduling
    case wakeAlarmPermission
    case wakeAlarmAudioFallback
    case wakeAlarmAudioUnavailable
    case reminders
    case syncQueue
}

struct ScheduleReconciliationWarning: Equatable {
    let scheduleID: UUID?
    let scheduleName: String?
    let service: ScheduleWarningService
    let message: String
}

@MainActor
@Observable
// swiftlint:disable:next type_body_length
final class AppModel {
    @ObservationIgnored private(set) weak var installation: InstallationSession?
    private(set) var installationGeneration: UUID?
    nonisolated let usesInstallation: Bool

    var permitsPresentation: Bool {
        if let accountRoot {
            return accountRoot.current === self && !isClosingAccount
        }
        guard usesInstallation else { return true }
        guard let installationGeneration else { return false }
        return installation?.permits(self, installationGeneration) == true
    }

    func attach(_ owner: InstallationSession, presentation: InstallationPresentation, restoring value: String) {
        guard usesInstallation, installation == nil, owner.current === self else { return }
        installation = owner
        switch presentation {
        case .chooser:
            authenticationState = .ready
            launchDestination = .authentication
        case let .owner(generation, profile, history, clips):
            installationGeneration = generation
            guard permitsPresentation else { return }
            self.profile = profile
            profileID = profile.id
            userID = profile.accountUserID
            checkIns = history
            personalClips = clips
            accountAccessState = .signedInMatching
            launchDestination = .home
            identifyAnalytics(userID: profile.accountUserID)
            observeEntitlementUpdates()
            restore(value, profileID: profile.id)
            applyInstallationMedia(.state)
            if let effects = owner.effects(for: self) {
                do {
                    alarmSchedules = try effects.schedules(generation)
                    updateLegacyScheduleSummary()
                    try effects.reconcile(generation)
                } catch {
                    reportInstallationScheduleFailure()
                }
            }
        case .closing:
            break
        }
    }

    func dismissInstallationPresentation() {
        guard usesInstallation else { return }
        applyInstallationMedia(.inactive)
        installationObscured = true
        cleanupStructuredExport()
        pendingLaunchRoute = nil
        presentedSheet = nil
        exportURL = nil
        audioExportURL = nil
        isPaywallPresented = false
        paywallSessionID = nil
        purchaseErrorMessage = nil
        purchasePendingMessage = nil
        isSleepSessionPresented = false
        isMorningCheckInPresented = false
        selectedCheckInID = nil
        feedbackMessage = nil
    }

    func retireInstallation() {
        guard usesInstallation else { return }
        launchDestination = .loading
        dismissInstallationPresentation()
        clearSessionState()
    }

    private(set) var launchDestination = LaunchDestination.loading
    var path: [AppRoute] = []
    var selectedTab = AppTab.sleep
    var isMorningCheckInPresented = false
    var presentedSheet: AppSheet?
    var feedbackMessage: String? {
        didSet { feedbackIsSuccess = false }
    }

    var feedbackIsSuccess = false
    var subscriptionEntitlement: SubscriptionEntitlementStatus = .inactive
    var isPaywallPresented: Bool = false
    private(set) var paywallSessionID: UUID?
    private(set) var paywallSource = "manual"
    @ObservationIgnored private var pendingOnboardingPlan: PendingOnboardingPlan = .none
    @ObservationIgnored private var isCompletingPlan = false
    @ObservationIgnored private var isSavingOnboardingSchedule = false
    var hasPresentedOnboardingPaywall: Bool {
        guard let profileID else { return false }
        return hasShownOnboardingPaywall(for: profileID)
    }

    var isPurchasing: Bool = false
    var isRestoring: Bool = false
    var availableProducts: [SubscriptionProductTier] = []
    private(set) var subscriptionGroupID: String?
    var purchaseErrorMessage: String?
    var purchasePendingMessage: String?
    private(set) var authenticationState = AuthenticationPresentationState.ready
    private(set) var accountAccessState = AccountAccessState.signedOut
    private(set) var savedAccountEntryHint = SavedAccountEntryHint.empty
    private(set) var profileID: UUID?
    private(set) var userID: UUID? {
        didSet {
            if oldValue != userID {
                bindStoreKitToCurrentAccount()
            }
        }
    }

    private(set) var questionnaireDraft: QuestionnaireDraft?
    private(set) var persona: PersonaAnswerAggregate?
    private(set) var personalClips: [PersonalAudioClipMetadata] = []
    private(set) var recoveryAudioDefault: LocalRecoveryAudioDefault?
    private(set) var sleepSchedule = SleepSchedule.defaultValue
    private(set) var alarmSchedules: [AlarmSchedule] = []
    private(set) var selectedAlarmScheduleID: UUID?
    private(set) var accountDeletionState = AccountDeletionState.idle
    private(set) var isDeletionCleanupRunning = false
    private(set) var deletionCleanupRecord: LocalDeletionCleanupRecord?
    private(set) var deletionCleanupFailure: LocalDeletionFailureKind?
    private(set) var hasUnverifiedDeletionCleanupMarker = false
    private(set) var startupRecoveryKind: StartupRecoveryKind?
    var reminderAuthorization = ReminderAuthorizationState.notDetermined
    private(set) var wakeAlarmOutcome = WakeAlarmSchedulingOutcome.notRequested
    private(set) var tonightScheduleSaveState = ScheduleSaveOutcome.idle
    private(set) var scheduleEditorSaveState = ScheduleSaveOutcome.idle
    @ObservationIgnored private(set) var wakeReconciliationWarnings: [UUID: ScheduleReconciliationWarning] = [:]
    @ObservationIgnored private(set) var syncQueueReconciliationWarnings: [UUID: ScheduleReconciliationWarning] = [:]
    var scheduleReconciliationWarnings: [UUID: ScheduleReconciliationWarning] {
        var merged = syncQueueReconciliationWarnings
        for (id, warning) in wakeReconciliationWarnings {
            merged[id] = warning
        }
        return merged
    }

    @ObservationIgnored private(set) var reminderReconciliationWarning: ScheduleReconciliationWarning?
    private(set) var checkIns: [SubmittedCheckIn] = []
    private(set) var partnerContact: PartnerContact?
    private(set) var playbackState = GroundingPlaybackState.idle
    private(set) var sleepSessionStartedAt: Date?
    var isSleepSessionPresented = false
    private(set) var isRecording = false
    private(set) var catalogAudioService: any CatalogAudioLibraryServicing
    @ObservationIgnored let catalogAudioPlayer = CatalogAudioPlayer()
    var selectedCatalogAsset: CatalogAudioAsset?
    private(set) var sleepTrackMetadataByID: [String: AudioCacheMetadata] = [:]
    private(set) var sleepPlayerDownloadError: String?
    @ObservationIgnored private var activeSleepTrackDownloadTasks: [String: Task<Void, Never>] = [:]
    private(set) var isCatalogNetworkAvailable = true
    private(set) var sleepPlayerTracks: [CatalogAudioAsset] = CatalogAudioManifest.bundled.assets.filter {
        $0.category == .quickUnwind || $0.category == .slowUnwind
    }

    private(set) var exportURL: URL?
    private(set) var audioExportURL: URL?
    private(set) var selectedCheckInID: UUID?
    private(set) var sleepTimerRemaining: TimeInterval?
    @ObservationIgnored private var sleepTimerTask: Task<Void, Never>?
    var isAlarmRinging: Bool = false
    private(set) var ringingAlarmSchedule: ScheduleUIModel?
    @ObservationIgnored var alarmSnoozeTask: Task<Void, Never>?
    @ObservationIgnored var snoozeFireDate: Date?
    @ObservationIgnored var foregroundAlarmMonitorTask: Task<Void, Never>?
    @ObservationIgnored var firedAlarmMinuteKeys: Set<String> = []
    @ObservationIgnored private var reminderAuthorizationRefreshGeneration = 0
    @ObservationIgnored private(set) var reminderAuthorizationRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var tonightScheduleSaveTask: Task<Void, Never>?
    @ObservationIgnored private var fallbackTonightScheduleID = UUID()
    @ObservationIgnored var sleepTabDraft: ScheduleUIModel?
    @ObservationIgnored var sleepTabLastSyncedSchedule: ScheduleUIModel?
    private(set) var tonightScheduleID: UUID?
    var profile: LocalProfile?
    var settings: AppSettings?

    var scheduleUIModels: [ScheduleUIModel] {
        alarmSchedules
            .sorted { ($0.sortOrder, $0.createdAt) < ($1.sortOrder, $1.createdAt) }
            .map { ScheduleUIModel($0) }
    }

    var selectedScheduleUIModel: ScheduleUIModel? {
        guard let selectedAlarmScheduleID,
              let schedule = alarmSchedules.first(where: { $0.id == selectedAlarmScheduleID })
        else { return nil }
        return ScheduleUIModel(schedule)
    }

    var tonightSchedule: AlarmSchedule? {
        guard !alarmSchedules.isEmpty else { return nil }

        if let tonightScheduleID,
           let existingTonight = alarmSchedules.first(where: { $0.id == tonightScheduleID })
        {
            return existingTonight
        }

        let now = Date()
        let calendar = Calendar.current
        let todayLocalDate = AlarmLocalDate(date: now, calendar: calendar)
        let tomorrowLocalDate = todayLocalDate.addingDays(1, calendar: calendar)
        let todayWeekday = todayLocalDate.date(in: calendar).map { calendar.component(.weekday, from: $0) }
            ?? calendar.component(.weekday, from: now)
        let tomorrowWeekday = (todayWeekday % 7) + 1
        let currentMinuteOfDay = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)

        let matchingEnabled = alarmSchedules.filter { schedule in
            guard schedule.isEnabled else { return false }
            switch schedule.kind {
            case .sleep:
                let matchesTonightBedtime = (schedule.weekdaysMask & (1 << (todayWeekday - 1))) != 0
                let yesterdayWeekday = ((todayWeekday + 5) % 7) + 1
                let matchesLastNightBedtime = currentMinuteOfDay < (schedule.wakeHour * 60 + schedule.wakeMinute)
                    && (schedule.weekdaysMask & (1 << (yesterdayWeekday - 1))) != 0
                return matchesTonightBedtime || matchesLastNightBedtime
            case .wakeOnlyRecurring:
                let matchesTomorrowWake = (schedule.weekdaysMask & (1 << (tomorrowWeekday - 1))) != 0
                let matchesTodayWake = currentMinuteOfDay < (schedule.wakeHour * 60 + schedule.wakeMinute)
                    && (schedule.weekdaysMask & (1 << (todayWeekday - 1))) != 0
                return matchesTomorrowWake || matchesTodayWake
            case .wakeOnlyOneTime:
                let matchesTodayOneTime = currentMinuteOfDay < (schedule.wakeHour * 60 + schedule.wakeMinute)
                    && schedule.oneTimeDate == todayLocalDate
                return schedule.oneTimeDate == tomorrowLocalDate || matchesTodayOneTime
            }
        }

        if let primary = matchingEnabled.first(where: { $0.kind == .sleep }) {
            tonightScheduleID = primary.id
            return primary
        }
        if let primary = matchingEnabled.first {
            tonightScheduleID = primary.id
            return primary
        }

        if let enabledSleep = alarmSchedules.first(where: { $0.isEnabled && $0.kind == .sleep }) {
            tonightScheduleID = enabledSleep.id
            return enabledSleep
        }
        if let enabled = alarmSchedules.first(where: { $0.isEnabled }) {
            tonightScheduleID = enabled.id
            return enabled
        }
        if let sleep = alarmSchedules.first(where: { $0.kind == .sleep }) {
            tonightScheduleID = sleep.id
            return sleep
        }

        let fallback = alarmSchedules.first
        tonightScheduleID = fallback?.id
        return fallback
    }

    var tonightScheduleUIModel: ScheduleUIModel {
        if let schedule = tonightSchedule {
            return ScheduleUIModel(schedule)
        }
        return ScheduleUIModel(
            id: fallbackTonightScheduleID,
            name: "Sleep schedule",
            kind: .sleep,
            bedtimeHour: sleepSchedule.sleepHour,
            bedtimeMinute: sleepSchedule.sleepMinute,
            wakeHour: sleepSchedule.wakeHour,
            wakeMinute: sleepSchedule.wakeMinute,
            repeatWeekdaysMask: sleepSchedule.weekdaysMask == 0 ? 0b0111_1111 : sleepSchedule.weekdaysMask,
            bedtimeReminderLeadMinutes: sleepSchedule.reminderLeadMinutes == 0 ? 15 : sleepSchedule.reminderLeadMinutes,
            preWakeReminderLeadMinutes: sleepSchedule.wakeReminderLeadMinutes,
            finalWakeAlarmEnabled: sleepSchedule.finalWakeAlarmEnabled,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: sleepSchedule.isEnabled
        )
    }

    var scheduleAudioOptions: [ScheduleUIAudioSelection] {
        var result: [ScheduleUIAudioSelection] = [
            .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
        ]
        if !usesInstallation,
           let selectedID = AlarmSoundSelectionStore.selectedAlarmAssetID(),
           selectedID != SystemAudioAssets.defaultAlarmAssetID,
           selectedID != SystemAudioAssets.defaultAlarmFileName
        {
            result.append(.catalog(id: selectedID, title: "Downloaded sound", isAvailable: true))
        }
        result.append(contentsOf: personalClips.enumerated().map { index, clip in
            .personal(
                id: clip.id,
                title: "Personal recording \(index + 1)",
                isAvailable: clip.availability == .ready
            )
        })
        return deduplicatedAudioSelections(result)
    }

    private func deduplicatedAudioSelections(_ options: [ScheduleUIAudioSelection]) -> [ScheduleUIAudioSelection] {
        var seenIDs = Set<String>()
        var seenTitles = Set<String>()
        var deduplicated: [ScheduleUIAudioSelection] = []

        for option in options {
            let normalizedID = canonicalAudioID(for: option)
            let normalizedTitle = option.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            if !seenIDs.contains(normalizedID), !seenTitles.contains(normalizedTitle) {
                seenIDs.insert(normalizedID)
                seenTitles.insert(normalizedTitle)
                deduplicated.append(option)
            }
        }
        return deduplicated
    }

    private func canonicalAudioID(for option: ScheduleUIAudioSelection) -> String {
        switch option {
        case let .bundled(id, _):
            if id == SystemAudioAssets.defaultAlarmAssetID || id == SystemAudioAssets.defaultAlarmFileName {
                return "bundled:\(SystemAudioAssets.defaultAlarmAssetID)"
            }
            return option.id
        default:
            return option.id
        }
    }

    func updatePartnerContact(_ contact: PartnerContact?) {
        partnerContact = contact
    }

    let environment: AppEnvironment
    let accessPolicy: AccessPolicy
    let providedAudio = ProvidedRecoveryAudio.approvedCatalog

    @ObservationIgnored weak var accountRoot: AccountSessionRoot?
    @ObservationIgnored private var isClosingAccount = false
    private(set) var store: IntegratedPhase1Store
    let authentication: any OAuthSessionServicing
    private(set) var subscriptionService: any SubscriptionServiceProtocol
    private let accountDeletionGateway: (any AccountDeletionGateway)?
    private let accountDeletionIdentifier: any IdentifierGenerating
    private let accountDeletionClock: any Phase1BClock
    private let audioFiles: PersonalAudioFileStore
    private let personalAlarmAudioPreparer: PersonalAlarmAudioPreparer
    private let audioController: RecoveryAudioController
    private let sleepSessionLiveActivities: SleepSessionLiveActivityController
    private let catalogAudioConfiguration: CatalogAudioRemoteConfiguration?
    let reminders: SleepReminderService
    private let wakeAlarms: WakeAlarmService
    private let logger: any PrivacySafeLogging
    let restorationCodec: RouteRestorationCodec
    private let deepLinkResolver: DeepLinkResolver

    @ObservationIgnored private var session: AuthenticationSessionMaterial?
    @ObservationIgnored private var accountDeletionCoordinator: AccountDeletionCoordinator?
    @ObservationIgnored private var pendingAccountDeletionSession: ReauthenticatedSession?

    private struct PendingLaunchRoute {
        let route: AppRoute
        let profileID: UUID?
        let userID: UUID?
    }

    @ObservationIgnored private var pendingLaunchRoute: PendingLaunchRoute?
    @ObservationIgnored private var activationTask: Task<Void, Never>?
    @ObservationIgnored private var activeDeletionCleanupTask: Task<Void, Never>?
    @ObservationIgnored private var activeDeletionCleanupToken: UUID?
    @ObservationIgnored private var activeDeletionCleanupRequestID: UUID?
    @ObservationIgnored private var activeStructuredExportTask: Task<Void, Never>?
    @ObservationIgnored private var activeStructuredExportToken: UUID?
    @ObservationIgnored private let structuredExportDirectory: URL
    @ObservationIgnored private let defaults: UserDefaults
    /// AUTH-1C attempt ownership: AppModel (MainActor-serialized) is the
    /// single authority for interactive sign-in attempts. Each attempt
    /// registers a distinct non-secret ID before its first suspension;
    /// the latest intentionally started attempt wins. Tests await
    /// `activeSignInTask` for deterministic per-attempt completion
    /// through all downstream processing.
    @ObservationIgnored private var currentSignInAttemptID: UUID?
    @ObservationIgnored var activeSignInTask: Task<Void, Never>?
    @ObservationIgnored private var entitlementUpdatesTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var catalogPlaybackTask: Task<Void, Never>?
    @ObservationIgnored private var catalogNetworkMonitor: NWPathMonitor?
    @ObservationIgnored private var recordingLimitTask: Task<Void, Never>?
    #if DEBUG
        @ObservationIgnored var allowsRealCatalogPlaybackInTests = false
    #endif
    @ObservationIgnored private var pendingRecordingClipID: UUID?
    @ObservationIgnored private(set) var alarmSchedulingStates: [UUID: AlarmScheduleSchedulingState] = [:]
    @ObservationIgnored private var scheduleSaveTokens: [UUID: UUID] = [:]
    @ObservationIgnored private var scheduleSaveTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var tonightScheduleSaveToken: UUID?
    @ObservationIgnored private var isShowingScheduleWarning = false
    @ObservationIgnored private var sleepSessionSourceTab: AppTab = .sleep
    let analytics: any UsageAnalyticsRecording
    @ObservationIgnored private var ownsAnalyticsIdentity = false
    @ObservationIgnored private var hasEnteredBackgroundSinceLaunch = false
    @ObservationIgnored private var hasTrackedColdOpen = false

    private struct SubscriptionPublicationToken: Equatable {
        let generation: UUID?
        let profileID: UUID?
        let userID: UUID?
    }

    private var subscriptionPublicationToken: SubscriptionPublicationToken {
        SubscriptionPublicationToken(
            generation: installationGeneration,
            profileID: profileID,
            userID: userID
        )
    }

    private func matchesSubscriptionPublication(_ token: SubscriptionPublicationToken) -> Bool {
        permitsPresentation && subscriptionPublicationToken == token
    }

    private func identifyAnalytics(userID: UUID?) {
        if let userID {
            ownsAnalyticsIdentity = true
            analytics.identify(userID: userID)
        } else if !usesInstallation
            || (ownsAnalyticsIdentity && (installation?.current == nil || installation?.current === self))
        {
            ownsAnalyticsIdentity = false
            analytics.identify(userID: nil)
        } else {
            ownsAnalyticsIdentity = false
        }
    }

    private func trackAnalytics(_ event: UsageAnalyticsEvent, parameters: [String: String] = [:]) {
        guard !usesInstallation || (permitsPresentation && ownsAnalyticsIdentity) else { return }
        analytics.track(event, parameters: parameters)
    }

    init(
        environment: AppEnvironment,
        accessPolicy: AccessPolicy,
        store: IntegratedPhase1Store,
        authentication: any OAuthSessionServicing,
        subscriptionService: any SubscriptionServiceProtocol = MockSubscriptionService(),
        accountDeletionGateway: (any AccountDeletionGateway)? = nil,
        accountDeletionIdentifier: any IdentifierGenerating = SystemIdentifierGenerator(),
        accountDeletionClock: any Phase1BClock = SystemPhase1BClock(),
        audioFiles: PersonalAudioFileStore = PersonalAudioFileStore(),
        audioController: RecoveryAudioController = RecoveryAudioController(),
        sleepSessionLiveActivities: SleepSessionLiveActivityController = SleepSessionLiveActivityController(),
        reminders: SleepReminderService = SleepReminderService(),
        wakeAlarms: WakeAlarmService = WakeAlarmService(),
        catalogAudioConfiguration: CatalogAudioRemoteConfiguration? = nil,
        catalogAudioService: (any CatalogAudioLibraryServicing)? = nil,
        logger: any PrivacySafeLogging,
        analytics: any UsageAnalyticsRecording = NoOpUsageAnalyticsRecorder(),
        restorationCodec: RouteRestorationCodec = RouteRestorationCodec(),
        deepLinkResolver: DeepLinkResolver = DeepLinkResolver(),
        structuredExportDirectory: URL = AppModel.defaultStructuredExportDirectory,
        defaults: UserDefaults = .standard,
        isolatedPresentation: Bool = false
    ) {
        usesInstallation = isolatedPresentation
        self.environment = environment
        self.accessPolicy = accessPolicy
        self.store = store
        self.authentication = authentication
        self.subscriptionService = subscriptionService
        self.accountDeletionGateway = accountDeletionGateway
        self.accountDeletionIdentifier = accountDeletionIdentifier
        self.accountDeletionClock = accountDeletionClock
        self.audioFiles = audioFiles
        self.personalAlarmAudioPreparer = PersonalAlarmAudioPreparer(fileStore: audioFiles)
        self.audioController = audioController
        self.sleepSessionLiveActivities = sleepSessionLiveActivities
        self.catalogAudioConfiguration = catalogAudioConfiguration
        self.catalogAudioService = catalogAudioService ?? UnavailableCatalogAudioService()
        self.reminders = reminders
        self.wakeAlarms = wakeAlarms
        self.logger = logger
        self.analytics = analytics
        self.restorationCodec = restorationCodec
        self.deepLinkResolver = deepLinkResolver
        self.structuredExportDirectory = structuredExportDirectory
        self.defaults = defaults
        guard !usesInstallation else { return }
        configureAudioCallbacks()
        SleepSessionAudioIntentBridge.shared.install { [weak self] action, presentSession in
            await self?.handleSleepSessionIntent(action, presentSession: presentSession) ?? false
        }
        SystemAudioAssets.ensureDefaultSoundsInstalled()
        startForegroundAlarmMonitoring()
        startCatalogNetworkMonitoring()
    }

    private func configureAudioCallbacks() {
        self.audioController.recordingEndedUnexpectedly = { [weak self] in
            self?.cancelRecording(reason: "Recording stopped before it could be saved. No partial recording was kept.")
        }
        self.audioController.playbackStateDidChange = { [weak self] state in
            self?.playbackState = state
            self?.updateSleepSessionLiveActivityForPlayback()
        }
        self.catalogAudioPlayer.playbackStateDidChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case let .playing(id), let .streaming(id):
                self.playbackState = .playing(id)
            case let .paused(id), let .interrupted(id):
                self.playbackState = .paused(id)
            case let .failed(assetID, _):
                self.playbackState = .visualFallback
                if !self.catalogAudioPlayer.isStreamingCurrentItem,
                   let asset = self.catalogAsset(forID: assetID),
                   asset.delivery == .downloadable
                {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        await self.catalogAudioService.invalidateCorruptLocalCache(for: asset)
                        if let refreshed = try? await self.catalogAudioService.state(
                            for: asset,
                            networkAvailable: self.isCatalogNetworkAvailable
                        ) {
                            self.sleepTrackMetadataByID[asset.id] = refreshed
                        }
                    }
                }
            case .idle, .offlineFallback:
                if case .playing = self.playbackState {
                    self.playbackState = .idle
                } else if case .paused = self.playbackState {
                    self.playbackState = .idle
                }
            }
            self.updateSleepSessionLiveActivityForPlayback()
        }
    }

    deinit {
        entitlementUpdatesTask?.cancel()
        catalogNetworkMonitor?.cancel()
        foregroundAlarmMonitorTask?.cancel()
        alarmSnoozeTask?.cancel()
        cancelPendingSnoozeBackupNotification()
    }

    private func startCatalogNetworkMonitoring() {
        #if DEBUG
            if ProcessInfo.processInfo.environment["SPC_UI_TEST_CATALOG_SCENARIO"] == "offline" {
                isCatalogNetworkAvailable = false
                return
            }
            if ProcessInfo.processInfo.environment["SPC_UI_TEST_CATALOG_SCENARIO"] != nil
                || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                || NSClassFromString("XCTestCase") != nil
            {
                return
            }
        #endif
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "app.sleepcompanion.catalog-network")
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.isCatalogNetworkAvailable = satisfied
            }
        }
        monitor.start(queue: queue)
        catalogNetworkMonitor = monitor
    }

    func activate(restoredState: String = "") {
        guard !usesInstallation, permitsPresentation else { return }
        // Never overlap startup restoration with an in-flight local deletion
        // cleanup operation (AUTH-2.2).
        if activeDeletionCleanupTask != nil {
            return
        }
        // Startup restoration takes ownership from any interactive
        // attempt (AUTH-1C): a provider result that completes after
        // activation starts belongs to a superseded attempt and is
        // discarded. Ordinary view redraws never call this — only the
        // launch task and the recoverable-error retry do.
        invalidateSignInAttempt()
        // onOpenURL can precede the first .task. Only a replacement invalidates that launch.
        if activationTask != nil {
            activationTask?.cancel()
            pendingLaunchRoute = nil
        }
        entitlementUpdatesTask?.cancel()
        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = nil

        observeEntitlementUpdates()

        #if DEBUG
            if applyUITestActivationOverrideIfRequested() {
                pendingLaunchRoute = nil
                return
            }
        #endif

        launchDestination = .loading
        activationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performActivation(restoredState: restoredState)
        }
    }

    /// A signed-in session owns its own StoreKit stream, cached status and in-flight refresh.
    /// Never retarget a running service to a different person, even during a same-device switch.
    private func bindStoreKitToCurrentAccount() {
        guard let previous = subscriptionService as? StoreKitSubscriptionService else { return }
        previous.retire()
        entitlementUpdatesTask?.cancel()
        subscriptionEntitlement = .inactive
        subscriptionService = userID.map { StoreKitSubscriptionService.live(for: $0) }
            ?? StoreKitSubscriptionService.live()
        Task { await previous.stopTransactionListener() }
    }

    private func observeEntitlementUpdates() {
        entitlementUpdatesTask?.cancel()
        let token = subscriptionPublicationToken
        entitlementUpdatesTask = Task { @MainActor [weak self] in
            guard let self,
                  !Task.isCancelled,
                  self.matchesSubscriptionPublication(token)
            else { return }
            let stream = await self.subscriptionService.entitlementUpdates
            guard !Task.isCancelled, self.matchesSubscriptionPublication(token) else {
                return
            }
            for await update in stream {
                guard !Task.isCancelled, self.matchesSubscriptionPublication(token) else {
                    break
                }
                self.applySubscriptionEntitlement(update)
            }
        }
    }

    #if DEBUG
        private func applyUITestActivationOverrideIfRequested() -> Bool {
            let environment = ProcessInfo.processInfo.environment
            if environment["SPC_UI_TEST_SUBSCRIPTION_FIXTURE"] != nil,
               environment["SPC_UI_TEST_AUTHENTICATED_USER_ID"] != nil
            {
                launchDestination = .home
                selectedTab = .me
                path = []
                availableProducts = SubscriptionProductTier.allCases
                return true
            }
            if ProcessInfo.processInfo.environment["SPC_UI_TEST_OPEN_AUDIO_LIBRARY"] == "1" {
                launchDestination = .home
                selectedTab = .me
                path = [.curatedAudioLibrary]
                trackColdOpenIfNeeded()
                return true
            }
            if environment["SPC_UI_TEST_OPEN_ME"] == "1" {
                if let rawID = environment["SPC_UI_TEST_AUTHENTICATED_USER_ID"], let id = UUID(uuidString: rawID) {
                    userID = id
                    observeEntitlementUpdates()
                    Task { [weak self] in await self?.loadSubscriptionsAndRefreshEntitlements() }
                }
                launchDestination = .home
                selectedTab = .me
                path = []
                availableProducts = SubscriptionProductTier.allCases
                return true
            }
            return false
        }
    #endif

    private func prepareAccountStore() -> Bool {
        do {
            if let accountRoot {
                guard accountRoot.current === self else { return false }
                store = try accountRoot.selectedStore()
            }
        } catch {
            startupRecoveryKind = .localDataUnavailable
            feedbackMessage = "Your protected local data could not be opened. Nothing was replaced."
            launchDestination = .recoverableError
            return false
        }
        return true
    }

    private func performActivation(restoredState: String) async {
        startupRecoveryKind = nil
        deletionCleanupFailure = nil
        guard prepareAccountStore() else { return }
        await activateSelectedStore(restoredState: restoredState)
    }

    private func activateSelectedStore(restoredState: String) async {
        // An interrupted local deletion must finish before inspecting any profile.
        // Fail closed with the protected cleanup record (AUTH-2.2).
        if await blockActivationIfLocalDeletionPending() {
            return
        }
        defer {
            if !Task.isCancelled {
                pendingLaunchRoute = nil
                trackColdOpenIfNeeded()
            }
        }
        Task { @MainActor [weak self] in
            guard let self,
                  !self.hasPendingLocalDeletionCleanup,
                  self.activeDeletionCleanupTask == nil
            else { return }
            try? await self.store.cleanupStructuredExports(
                in: self.structuredExportDirectory,
                maximumEntries: 64
            )
        }
        await configureCatalogAudioServiceIfAvailable()
        reminderAuthorization = await reminders.authorizationState()
        await loadSubscriptionsAndRefreshEntitlements()
        do {
            try Task.checkCancellation()
            #if DEBUG
                try await AppCompositionRoot.seedAuthenticatedUITestProfileIfRequested(in: store)
            #endif
            // Credentials can outlive the app container. Only attempt refresh or
            // legacy migration when this installation already has a linked owner.
            let localProfileID = try await store.automaticRestoreProfileID()
            try Task.checkCancellation()
            let restored = localProfileID == nil ? nil : try await authentication.restore()
            try Task.checkCancellation()
            guard let localProfileID, let restoreResult = restored else {
                let hint = try await store.savedAccountEntryHint()
                try Task.checkCancellation()
                savedAccountEntryHint = hint
                launchDestination = .splash
                authenticationState = authentication.isConfigured ? .ready : .configurationRequired
                accountAccessState = .signedOut
                return
            }
            try await resume(
                profileID: localProfileID,
                session: restoreResult.session,
                restoredState: restoredState,
                credentialRecovery: restoreResult.allowsCredentialRecovery
            )
            #if DEBUG
                applyUITestShowcaseRouteIfRequested()
            #endif
            openPendingLaunchRouteIfEligible()
        } catch where Task.isCancelled {
            return
        } catch AuthenticationError.expired {
            session = nil
            savedAccountEntryHint = await (try? store.savedAccountEntryHint()) ?? .empty
            authenticationState = .sessionExpired
            accountAccessState = .expired
            launchDestination = .authentication
        } catch AuthenticationError.keychainFailure {
            deletionCleanupFailure = nil
            startupRecoveryKind = .sessionLocked
            feedbackMessage = "Your protected session is temporarily locked. Unlock your device and tap Try again."
            launchDestination = .recoverableError
        } catch AuthenticationError.wrongAccount {
            session = nil
            savedAccountEntryHint = await (try? store.savedAccountEntryHint()) ?? .empty
            authenticationState = .failed
            accountAccessState = .wrongAccount
            feedbackMessage = "This iPhone has data saved for another account. " +
                "Sign in with the account you used here before."
            launchDestination = .authentication
        } catch is AuthenticationError {
            session = nil
            authenticationState = .failed
            accountAccessState = .signedOut
            feedbackMessage = "Authentication failed. Please sign in again."
            launchDestination = .authentication
        } catch {
            deletionCleanupFailure = nil
            startupRecoveryKind = .localDataUnavailable
            feedbackMessage = "Your protected local data could not be opened. Nothing was replaced."
            launchDestination = .recoverableError
        }
    }

    /// Opens a Scene-persisted pending route when the fresh session is
    /// eligible (AUTH-2.1 helper keeps `performActivation` small).
    private func openPendingLaunchRouteIfEligible() {
        if let pending = pendingLaunchRoute,
           launchDestination == .home,
           accountAccessState == .signedInMatching,
           pending.profileID == nil || pending.profileID == profileID,
           pending.userID == nil || pending.userID == userID
        {
            pendingLaunchRoute = nil
            open(pending.route)
        }
    }

    private func loadSubscriptionsAndRefreshEntitlements() async {
        // Before an accepted login, there is no StoreKit owner to refresh.
        if let live = subscriptionService as? StoreKitSubscriptionService, live.userID == nil {
            return
        }
        guard !usesInstallation || permitsPresentation else { return }
        let token = subscriptionPublicationToken
        do {
            let products = try await subscriptionService.loadProducts()
            guard !Task.isCancelled, matchesSubscriptionPublication(token) else { return }
            let tiers = products.compactMap { SubscriptionProductTier(productID: $0.id) }
            availableProducts = tiers.isEmpty ? SubscriptionProductTier.allCases : tiers
            let groupID = await subscriptionService.subscriptionGroupID
            guard !Task.isCancelled, matchesSubscriptionPublication(token) else { return }
            subscriptionGroupID = groupID
        } catch {
            guard !Task.isCancelled, matchesSubscriptionPublication(token) else { return }
            availableProducts = SubscriptionProductTier.allCases
        }
        guard !Task.isCancelled, matchesSubscriptionPublication(token) else { return }
        await refreshSubscriptionStatus()
    }

    private func trackColdOpenIfNeeded() {
        guard !hasTrackedColdOpen else { return }
        hasTrackedColdOpen = true
        trackAnalytics(.appOpened, parameters: ["open_type": "cold"])
    }

    func trackRecordingPlayed(source: String, assetID: String? = nil, category: String? = nil) {
        var params: [String: String] = ["source": source]
        if let assetID {
            params["asset_id"] = assetID
        }
        if let category {
            params["category"] = category
        }
        trackAnalytics(.recordingPlayed, parameters: params)
    }

    #if DEBUG
        // swiftlint:disable:next cyclomatic_complexity
        private func applyUITestShowcaseRouteIfRequested() {
            guard let requestedRoute = ProcessInfo.processInfo.environment["SPC_UI_TEST_SHOWCASE_ROUTE"],
                  launchDestination == .home
            else { return }

            isMorningCheckInPresented = false
            path = []

            switch requestedRoute {
            case "sleep":
                selectedTab = .sleep
            case "home":
                selectedTab = .home
            case "journal":
                selectedTab = .sleep
            case "activity":
                selectedTab = .home
            case "me":
                selectedTab = .me
            case "audio-library":
                selectedTab = .sleep
                path = [.audioLibrary]
            case "audio-player", "player":
                selectedTab = .sleep
                path = [.audioPlayer]
            case "curated-audio-library":
                selectedTab = .me
                path = [.curatedAudioLibrary]
            case "sleep-schedule":
                selectedTab = .sleep
                path = [.sleepSchedule]
            case "morning-check-in":
                selectedTab = .sleep
                isMorningCheckInPresented = true
            case "check-in-history":
                selectedTab = .sleep
                path = [.checkInHistory]
            case "check-in-detail":
                selectedTab = .sleep
                selectedCheckInID = checkIns.first?.id
                path = [.checkInDetail]
            case "edit-questionnaire":
                selectedTab = .me
                path = [.editQuestionnaire]
            case "accessibility":
                selectedTab = .me
                path = [.accessibility]
            case "data-privacy":
                selectedTab = .me
                path = [.dataPrivacy]
            case "help-legal":
                selectedTab = .me
                path = [.helpLegal]
            case "account":
                selectedTab = .me
                path = [.account]
            case "edit-profile":
                selectedTab = .me
                path = [.editProfile]
            case "default-settings":
                selectedTab = .me
                path = [.defaultSettings]
            default:
                break
            }
        }

        func setLaunchDestinationForTesting(_ destination: LaunchDestination) {
            launchDestination = destination
        }

        func setSessionForTesting(profileID: UUID?, userID: UUID?, settings: AppSettings? = nil) {
            tonightScheduleSaveTask?.cancel()
            tonightScheduleSaveTask = nil
            tonightScheduleSaveToken = nil
            for task in scheduleSaveTasks.values {
                task.cancel()
            }
            scheduleSaveTasks = [:]
            scheduleSaveTokens = [:]
            wakeReconciliationWarnings = [:]
            syncQueueReconciliationWarnings = [:]
            reminderReconciliationWarning = nil
            tonightScheduleSaveState = .idle
            scheduleEditorSaveState = .idle
            isShowingScheduleWarning = false
            sleepSessionStartedAt = nil
            isSleepSessionPresented = false
            self.profileID = profileID
            self.userID = userID
            if let profileID {
                self.settings = settings ?? AppSettings(
                    profileID: profileID,
                    preferredGroundingAssetID: nil,
                    preferredModality: .audio,
                    hapticsEnabled: true,
                    lastSelectedHistoryPeriod: .sevenDays,
                    diagnosticsEnabled: false,
                    defaultSleepSupport: .quickSleep,
                    defaultPostEpisodeSupport: .calmingAudio,
                    updatedAt: Date(),
                    revision: 1
                )
            } else {
                self.settings = settings
            }
        }

        func setAlarmSchedulesForTesting(_ schedules: [AlarmSchedule]) {
            alarmSchedules = schedules
        }

        func setPlaybackStateForTesting(_ state: GroundingPlaybackState) {
            playbackState = state
        }

        func setPersonalClipsForTesting(_ clips: [PersonalAudioClipMetadata]) {
            personalClips = clips
        }

        func setPartnerContactForTesting(_ contact: PartnerContact?) {
            partnerContact = contact
        }

        func setRecoveryAudioDefaultForTesting(_ fallback: LocalRecoveryAudioDefault?) {
            recoveryAudioDefault = fallback
        }
    #endif

    private func configureCatalogAudioServiceIfAvailable() async {
        guard let catalogAudioConfiguration else { return }
        do {
            catalogAudioService = try await store.makeCatalogAudioService(
                configuration: catalogAudioConfiguration
            )
        } catch {
            catalogAudioService = UnavailableCatalogAudioService()
        }
    }

    func continueFromSplash() {
        guard launchDestination == .splash else { return }
        launchDestination = .introduction(0)
    }

    func advanceIntroduction(from page: Int) {
        if page + 1 < FeatureIntroductionPage.allCases.count {
            launchDestination = .introduction(page + 1)
        } else {
            launchDestination = .authentication
        }
    }

    func skipIntroduction() {
        guard case .introduction = launchDestination else { return }
        launchDestination = .authentication
    }

    /// Synchronous UI entry point (kept compatible with the
    /// `AppRootView` function reference). Registers a new attempt
    /// synchronously — before any suspension — superseding and
    /// cooperatively cancelling prior work, then runs the attempt on a
    /// stored task that callers and tests can await to completion.
    func signIn(provider: AuthenticationProvider) {
        if let accountRoot {
            guard accountRoot.current === self, !isClosingAccount, userID == nil,
                  launchDestination == .authentication else { return }
        }
        if usesInstallation {
            installation?.choose(provider, from: self)
            return
        }
        pendingLaunchRoute = nil
        guard authentication.isConfigured else {
            authenticationState = .configurationRequired
            return
        }
        // Fail-closed deletion cleanup owns the UI (AUTH-2.2): no sign-in
        // may publish or recreate a profile while cleanup is pending.
        guard !hasPendingLocalDeletionCleanup, activeDeletionCleanupTask == nil else { return }
        // Interactive entry takes ownership from startup restoration.
        activationTask?.cancel()
        activationTask = nil
        let attemptID = UUID()
        currentSignInAttemptID = attemptID
        activeSignInTask?.cancel()
        authenticationState = .processing(provider)
        accountDeletionState = .idle
        feedbackMessage = nil
        activeSignInTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSignIn(provider: provider, attemptID: attemptID)
        }
    }

    private func isCurrentSignInAttempt(_ attemptID: UUID) -> Bool {
        currentSignInAttemptID == attemptID
    }

    /// Superseding entry, logout, explicit cancellation, and lifecycle
    /// transitions that take ownership all invalidate prior work here.
    /// Cancellation is cooperative; every downstream boundary also
    /// rechecks ownership, because provider callbacks may ignore it.
    private func invalidateSignInAttempt() {
        currentSignInAttemptID = nil
        activeSignInTask?.cancel()
        activeSignInTask = nil
    }

    /// After expiry or an interrupted logout, no in-memory profile may remain.
    /// Withdraw the last local owner's system effects before accepting another.
    private func prepareForAccountChange(to destination: IntegratedPhase1Store) async throws {
        guard store.location.accountFolder != destination.location.accountFolder,
              let oldProfile = try await store.automaticRestoreProfileID() else { return }
        try Task.checkCancellation()
        let schedules = try await store.alarmSchedules(profileID: oldProfile)
        try Task.checkCancellation()
        try await removeScheduleEffects(schedules)
        try Task.checkCancellation()
        await sleepSessionLiveActivities.end()
        cancelPendingSnoozeBackupNotification()
        await cleanupAllStructuredExports()
    }

    private func validatedStore(for candidate: AuthenticationSessionMaterial) async throws -> IntegratedPhase1Store {
        let destination: IntegratedPhase1Store
        if let accountRoot {
            guard authentication.currentSDKOwnerID == candidate.userID else {
                throw AuthenticationError.wrongAccount
            }
            destination = try await accountRoot.destination(for: candidate.userID)
        } else {
            destination = store
        }
        try await destination.validateAuthenticatedCandidate(session: candidate)
        try await prepareForAccountChange(to: destination)
        return destination
    }

    private func prepareCatalog(for destination: IntegratedPhase1Store) async -> (any CatalogAudioLibraryServicing)? {
        guard accountRoot != nil, let catalogAudioConfiguration else { return nil }
        do {
            return try await destination.makeCatalogAudioService(configuration: catalogAudioConfiguration)
        } catch {
            return UnavailableCatalogAudioService()
        }
    }

    private func commitSelection(_ destination: IntegratedPhase1Store, attemptID: UUID) throws {
        guard let accountRoot else { return }
        guard accountRoot.current === self, isCurrentSignInAttempt(attemptID),
              !Task.isCancelled else { throw CancellationError() }
        try accountRoot.select(destination)
        if store.location.accountFolder != destination.location.accountFolder {
            try? ManualEpisodeActivationStore.live().discardPending()
        }
        store = destination
    }

    private func performSignIn(provider: AuthenticationProvider, attemptID: UUID) async {
        defer {
            // Only the owning attempt clears its own registration; a
            // stale task must not reset a newer attempt's handle.
            if currentSignInAttemptID == attemptID {
                currentSignInAttemptID = nil
                activeSignInTask = nil
            }
        }
        do {
            // AUTH-1B.1 acceptance order: (1) provider candidate (no
            // app identity, no success event, SDK may already hold a
            // session but it authorizes nothing yet), (2) read-only
            // local preparation — a rejected candidate creates no
            // profile, queue work, or sync worker, (3) durable Keychain
            // acceptance (rejects a conflicting SDK owner, so app A is
            // never accepted over SDK B), (4) transactional local
            // activation with enqueue/recovery/worker only now, and only
            // then (5) publication (identity, Home/onboarding,
            // analytics, device refresh). Cross-store atomicity is not
            // claimed. If activation rejects after acceptance, the
            // just-written identity is withdrawn when it still matches
            // the candidate (never a newer replacement), leaving no
            // accepted rejected identity and no phantom binding; a retry
            // re-runs every step idempotently without publication.
            // Cancellation is checked between each durable boundary.
            guard isCurrentSignInAttempt(attemptID), !Task.isCancelled else { return }
            let candidate = try await authentication.signIn(provider: provider, attemptID: attemptID)
            guard isCurrentSignInAttempt(attemptID) else { return }
            try Task.checkCancellation()
            let destination = try await validatedStore(for: candidate)
            guard isCurrentSignInAttempt(attemptID) else { return }
            try Task.checkCancellation()
            try await authentication.acceptSignIn(candidate, attemptID: attemptID)
            guard isCurrentSignInAttempt(attemptID) else { return }
            let snapshot = try await activateAcceptedCandidate(candidate, attemptID: attemptID, store: destination)
            guard isCurrentSignInAttempt(attemptID) else { return }
            try Task.checkCancellation()
            // AUTH-1B.2: recheck authorization before publication — the
            // shared SDK session may have changed while activation was
            // suspended. Never publish a candidate the SDK no longer
            // authorizes. Success is recorded only after this passes.
            let catalog = await prepareCatalog(for: destination)
            try await confirmSDKOwnerMatches(candidate, attemptID: attemptID)
            guard isCurrentSignInAttempt(attemptID) else { return }
            try commitSelection(destination, attemptID: attemptID)
            if let catalog {
                catalogAudioService = catalog
            }
            authentication.recordSignInSucceeded()
            publish(snapshot: snapshot, session: candidate, restoredState: "")
            authenticationState = .ready
        } catch {
            // AUTH-1C: a stale attempt's error, feedback, and state
            // changes are all discarded; the newer attempt owns the UI.
            guard isCurrentSignInAttempt(attemptID) else { return }
            applySignInFailure(error)
        }
    }

    /// Current-attempt failure mapping (extracted from the original
    /// `signIn` catch chain, behavior unchanged).
    private func applySignInFailure(_ error: any Error) {
        if error is CancellationError {
            // Distinct from rejection or failure: the attempt was
            // interrupted after durable acceptance, so the accepted
            // identity is kept as recoverable state for retry.
            authenticationState = .cancelled
            return
        }
        guard let authError = error as? AuthenticationError else {
            authenticationState = .failed
            feedbackMessage = "Sign-in could not be completed. Try again later."
            return
        }
        switch authError {
        case .cancelled:
            authenticationState = .cancelled
        case .networkUnavailable:
            authenticationState = .failed
            feedbackMessage = "Network connection is unavailable. Check your connection and try again."
        case .serverRejected:
            authenticationState = .failed
            feedbackMessage = "Sign-in was rejected by the server. Try again later."
        case .externalProviderUnavailable:
            authenticationState = .failed
            feedbackMessage = "Sign-in did not finish. Check the provider configuration and try again."
        case .wrongAccount:
            // Thrown by validation, SDK-guarded acceptance, or the
            // transactional activation guard when the candidate does not
            // match the protected local profile on this device.
            accountAccessState = .wrongAccount
            authenticationState = .failed
            feedbackMessage = "This iPhone has data saved for another account. " +
                "Sign in with the account you used here before."
            refreshWrongAccountHint()
        case .keychainFailure:
            authenticationState = .failed
            feedbackMessage = "Your protected session is temporarily locked. Unlock your device and try again."
        default:
            authenticationState = .failed
            feedbackMessage = "Sign-in could not be completed. Try again later."
        }
    }

    /// Refreshes the returning-account hint after a wrong-account rejection
    /// (AUTH-2.1 helper keeps `applySignInFailure` small). Reads the
    /// protected local binding and applies it only while the rejection
    /// still stands.
    private func refreshWrongAccountHint() {
        Task { @MainActor [weak self] in
            guard let self, self.accountAccessState == .wrongAccount else { return }
            let hint = await (try? self.store.savedAccountEntryHint()) ?? .empty
            if self.accountAccessState == .wrongAccount {
                self.savedAccountEntryHint = hint
            }
        }
    }

    /// Post-acceptance activation with rollback (AUTH-1B.1). Runs only after
    /// durable Keychain acceptance, so enqueue/recovery/worker start here —
    /// never for a rejected candidate. If the transactional guard rejects
    /// after acceptance, withdraws the just-written identity when it still
    /// matches the candidate (never a newer replacement). Other activation
    /// failures keep the accepted identity as recoverable state for retry.
    /// A withdrawal failure is logged by the service; the original error
    /// propagates and access stays closed.
    private func activateAcceptedCandidate(
        _ candidate: AuthenticationSessionMaterial,
        attemptID: UUID,
        store: IntegratedPhase1Store
    ) async throws -> Phase1ResumeSnapshot {
        do {
            // Interactive recovery requires usable, verified matching
            // authorization at activation time (AUTH-1C prerequisite A):
            // recheck SDK ownership here, after validation and acceptance,
            // so an SDK session that disappeared or changed during
            // preparation cannot re-arm parked work. The post-activation
            // recheck before publication remains the final guard.
            let recovery = authentication.currentSDKOwnerID == candidate.userID
                && !candidate.accessToken.isEmpty && !candidate.refreshToken.isEmpty
            if accountRoot != nil, !recovery {
                throw AuthenticationError.wrongAccount
            }
            return try await store.resume(
                session: candidate,
                credentialRecovery: recovery,
                attemptID: attemptID
            )
        } catch {
            if let authError = error as? AuthenticationError, authError == .wrongAccount {
                try? await authentication.withdrawAcceptedSignInIfCurrentMatches(
                    candidate,
                    attemptID: attemptID
                )
            }
            throw error
        }
    }

    /// AUTH-1B.2 pre-publication recheck. A mismatch is a wrongAccount with
    /// the same just-accepted-identity rollback; the original cause
    /// propagates and access stays closed until safe recovery.
    private func confirmSDKOwnerMatches(
        _ candidate: AuthenticationSessionMaterial,
        attemptID: UUID
    ) async throws {
        guard authentication.currentSDKOwnerID == candidate.userID else {
            try? await authentication.withdrawAcceptedSignInIfCurrentMatches(
                candidate,
                attemptID: attemptID
            )
            throw AuthenticationError.wrongAccount
        }
    }

    func answer(
        frequency: EpisodeFrequency? = nil,
        feeling: PostEpisodeFeeling? = nil,
        context: CalmingPersonContext? = nil
    ) {
        guard let profileID, let userID else { return }
        let now = Date()
        let current = questionnaireDraft ?? QuestionnaireDraft(
            id: UUID(),
            profileID: profileID,
            accountUserID: userID,
            episodeFrequency: nil,
            postEpisodeFeeling: nil,
            calmingPersonContext: nil,
            createdAt: now,
            updatedAt: now
        )
        let updated = QuestionnaireDraft(
            id: current.id,
            profileID: profileID,
            accountUserID: userID,
            episodeFrequency: frequency ?? current.episodeFrequency,
            postEpisodeFeeling: feeling ?? current.postEpisodeFeeling,
            calmingPersonContext: context ?? current.calmingPersonContext,
            createdAt: current.createdAt,
            updatedAt: now
        )
        questionnaireDraft = updated
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await store.saveDraft(updated)
                if let next = updated.firstUnansweredQuestion {
                    launchDestination = .question(next)
                } else {
                    persona = try await store.completeQuestionnaire(
                        profileID: profileID,
                        userID: userID
                    )
                    questionnaireDraft = nil
                    launchDestination = .personalAudio
                }
            } catch {
                feedbackMessage =
                    "Your answer could not be saved. Try again; no persona was created from partial answers."
            }
        }
    }

    func continueFromRecommendedSetup() {
        guard persona != nil else { return }
        launchDestination = .sleepSchedule
    }

    func continueFromAudioSetup() {
        guard persona != nil else { return }
        launchDestination = .recommendedSetup
    }

    func saveSleepSchedule(_ schedule: SleepSchedule, requestPermission: Bool) {
        guard !usesInstallation, let profileID, let userID, schedule.isValid else {
            feedbackMessage = "Choose a valid sleep and wake time."
            return
        }
        guard permitsPresentation, !isSavingOnboardingSchedule, launchDestination != .chooseYourPlan else { return }
        let isCompletingOnboarding = launchDestination == .sleepSchedule
        isSavingOnboardingSchedule = isCompletingOnboarding
        let plan: PendingOnboardingPlan = if isCompletingOnboarding {
            requestPermission ? .showThenRequestReminders : .show
        } else {
            .none
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { isSavingOnboardingSchedule = false }
            do {
                let wakePreference = try await store.saveSchedule(
                    schedule,
                    profileID: profileID,
                    userID: userID,
                    pendingPlan: plan
                )
                guard permitsPresentation, self.userID == userID, self.profileID == profileID else { return }
                if self.profile?.id == profileID,
                   self.profile?.onboardingCompletedAt == nil
                {
                    self.profile?.onboardingCompletedAt = wakePreference.updatedAt
                }
                sleepSchedule = schedule
                let namedSchedule = AlarmSchedule(
                    legacy: schedule,
                    id: wakePreference.id,
                    profileID: profileID,
                    createdAt: wakePreference.createdAt,
                    updatedAt: wakePreference.updatedAt
                )
                alarmSchedules = [namedSchedule]
                if isCompletingOnboarding {
                    guard launchDestination == .sleepSchedule else { return }
                    resumeOnboardingPlan(plan)
                    return
                }
                launchDestination = .home
                resetNavigation()
                selectedTab = .home
                await refreshScheduleDeviceArtifacts(
                    requestPermission: requestPermission,
                    userID: userID,
                    profileID: profileID,
                    surfaceWakeAlarmWarnings: true
                )
            } catch {
                guard self.userID == userID, self.profileID == profileID else { return }
                feedbackMessage =
                    "The schedule could not be saved. You can continue using Sleep Paralysis Companion " +
                    "without reminders."
            }
        }
    }

    func beginNewSchedule() {
        guard alarmSchedules.count < AlarmSchedule.maximumCount else {
            feedbackMessage = "You can create up to \(AlarmSchedule.maximumCount) schedules."
            return
        }
        selectedAlarmScheduleID = nil
    }

    func editSchedule(_ schedule: ScheduleUIModel) {
        selectedAlarmScheduleID = schedule.id
    }

    func openAlarmScheduleSummary() {
        selectTab(.sleep)
    }

    private func reportInstallationScheduleFailure() {
        feedbackMessage = "Your schedules are saved. Check permissions and try again to update reminders and alarms."
        isShowingScheduleWarning = true
    }

    private func saveInstallationSchedules(_ proposed: [AlarmSchedule], id: UUID, tonight: Bool = false) -> Bool {
        guard let generation = installationGeneration,
              let effects = installation?.effects(for: self) else { return false }
        do {
            try effects.persist(proposed, generation: generation)
        } catch {
            feedbackMessage = "The schedule could not be saved. Nothing was replaced."
            return false
        }
        alarmSchedules = proposed.sorted { ($0.sortOrder, $0.createdAt) < ($1.sortOrder, $1.createdAt) }
        if let saved = proposed.first(where: { $0.id == id }) {
            let outcome = ScheduleSaveOutcome.savedLocally(scheduleID: id, isEnabled: saved.isEnabled)
            if tonight {
                tonightScheduleID = id
                tonightScheduleSaveState = outcome
            } else {
                scheduleEditorSaveState = outcome
            }
        } else if tonightScheduleID == id {
            tonightScheduleID = nil
        }
        sleepSchedule = .defaultValue
        updateLegacyScheduleSummary()
        clearIntermediateScheduleRoutes()
        do {
            try effects.reconcile(generation)
        } catch {
            reportInstallationScheduleFailure()
        }
        return true
    }

    private func scheduleValidationFeedback(proposed: [AlarmSchedule]) -> String? {
        do {
            try AlarmScheduleValidator.validate(proposed)
            return nil
        } catch AlarmScheduleValidationError.maximumSchedulesExceeded(limit: _) {
            return "You can create up to \(AlarmSchedule.maximumCount) schedules."
        } catch AlarmScheduleValidationError.collision(_) {
            return "This alarm collides with another enabled schedule. Choose a different time or reminder."
        } catch {
            return "Choose valid times, repeat days, and reminder settings."
        }
    }

    private struct ScheduleSaveContext {
        let token: UUID
        let profileID: UUID
        let userID: UUID
    }

    private func isCurrentScheduleSave(_ scheduleID: UUID, context: ScheduleSaveContext) -> Bool {
        !Task.isCancelled && matchesScheduleEdit(scheduleID, context: context)
    }

    private func matchesScheduleEdit(_ scheduleID: UUID, context: ScheduleSaveContext) -> Bool {
        userID == context.userID && profileID == context.profileID && scheduleSaveTokens[scheduleID] == context.token
    }

    private func replaceScheduleInMemory(_ schedule: AlarmSchedule) {
        if let index = alarmSchedules.firstIndex(where: { $0.id == schedule.id }) {
            alarmSchedules[index] = schedule
        }
    }

    private func prepareScheduleForSave(
        _ schedule: AlarmSchedule,
        context: ScheduleSaveContext
    ) async throws -> AlarmSchedule? {
        guard case let .personal(clipID)? = schedule.wakeAudio?.reference else { return schedule }
        var candidate = schedule
        if let clip = personalClips.first(where: { $0.id == clipID }) {
            let prepared = try await personalAlarmAudioPreparer.prepare(clip: clip)
            candidate.wakeAudio?.localFileName = prepared.fileName
            candidate.wakeAudio?.availability = .available
        } else {
            candidate.wakeAudio?.localFileName = nil
            candidate.wakeAudio?.availability = .unavailableOnThisDevice
        }
        guard isCurrentScheduleSave(schedule.id, context: context) else { return nil }
        replaceScheduleInMemory(candidate)
        return candidate
    }

    @discardableResult
    func saveScheduleUI(_ value: ScheduleUIModel, autoStartUnwind: Bool = false) -> Bool {
        guard permitsPresentation else { return false }
        guard let profileID, let userID else { return false }
        let existing = alarmSchedules.first(where: { $0.id == value.id })
        let schedule = value.domainValue(
            profileID: profileID,
            existing: existing,
            sortOrder: existing?.sortOrder ?? alarmSchedules.count
        )
        var proposed = alarmSchedules.filter { $0.id != schedule.id }
        proposed.append(schedule)
        if let message = scheduleValidationFeedback(proposed: proposed) {
            feedbackMessage = message
            scheduleEditorSaveState = .failedLocally(scheduleID: schedule.id, message: message)
            return false
        }

        if usesInstallation {
            return saveInstallationSchedules(proposed, id: schedule.id)
        }
        scheduleSaveTasks[schedule.id]?.cancel()
        if tonightScheduleID == schedule.id {
            tonightScheduleSaveTask?.cancel()
            tonightScheduleSaveToken = nil
        }

        let token = UUID()
        scheduleSaveTokens[schedule.id] = token
        let context = ScheduleSaveContext(token: token, profileID: profileID, userID: userID)
        scheduleEditorSaveState = .pending(scheduleID: schedule.id)
        alarmSchedules = proposed.sorted { ($0.sortOrder, $0.createdAt) < ($1.sortOrder, $1.createdAt) }
        selectedAlarmScheduleID = schedule.id
        updateLegacyScheduleSummary()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.scheduleSaveTokens[schedule.id] == token {
                    self.scheduleSaveTasks[schedule.id] = nil
                }
            }
            await self.persistScheduleEditorSave(
                schedule,
                context: context,
                previousSchedule: existing,
                autoStartUnwind: autoStartUnwind
            )
        }
        scheduleSaveTasks[schedule.id] = task
        return true
    }

    private func persistScheduleEditorSave(
        _ schedule: AlarmSchedule,
        context: ScheduleSaveContext,
        previousSchedule: AlarmSchedule?,
        autoStartUnwind: Bool
    ) async {
        do {
            guard let candidate = try await prepareScheduleForSave(schedule, context: context) else { return }
            let persisted = try await store.saveAlarmSchedule(
                candidate,
                profileID: context.profileID,
                userID: context.userID
            )
            guard isCurrentScheduleSave(schedule.id, context: context) else { return }
            if self.profile?.id == context.profileID,
               self.profile?.onboardingCompletedAt == nil
            {
                self.profile?.onboardingCompletedAt = persisted.updatedAt
            }
            replaceScheduleInMemory(persisted)
            updateLegacyScheduleSummary()
            trackAnalytics(.alarmSaved, parameters: ["enabled": persisted.isEnabled ? "true" : "false"])
            clearSyncQueueWarning(for: persisted.id)
            scheduleEditorSaveState = .savedLocally(
                scheduleID: persisted.id,
                isEnabled: persisted.isEnabled
            )
        } catch let AlarmScheduleSaveError.postCommitSyncQueueFailed(committed, _) {
            guard isCurrentScheduleSave(schedule.id, context: context) else { return }
            replaceScheduleInMemory(committed)
            updateLegacyScheduleSummary()
            trackAnalytics(.alarmSaved, parameters: ["enabled": committed.isEnabled ? "true" : "false"])
            syncQueueReconciliationWarnings[committed.id] = ScheduleReconciliationWarning(
                scheduleID: committed.id,
                scheduleName: committed.name,
                service: .syncQueue,
                message: "\"\(committed.name)\" was saved locally, but sync queuing failed."
            )
            scheduleEditorSaveState = .savedLocally(
                scheduleID: committed.id,
                isEnabled: committed.isEnabled
            )
            feedbackMessage = composedScheduleWarningMessage()
            isShowingScheduleWarning = true
        } catch {
            guard isCurrentScheduleSave(schedule.id, context: context) else { return }
            rollbackScheduleEdit(scheduleID: schedule.id, previousSchedule: previousSchedule)
            updateLegacyScheduleSummary()
            let errorMessage = "The schedule could not be saved. Nothing was replaced."
            scheduleEditorSaveState = .failedLocally(scheduleID: schedule.id, message: errorMessage)
            feedbackMessage = errorMessage
            return
        }

        if autoStartUnwind {
            selectedTab = .sleep
            clearIntermediateScheduleRoutes()
            startUnwindSession()
        } else if path.last == .alarmScheduleEditor {
            setPath(Array(path.dropLast()))
        }

        await refreshScheduleDeviceArtifacts(
            requestPermission: false,
            userID: context.userID,
            profileID: context.profileID
        )
    }

    func toggleScheduleUI(_ value: ScheduleUIModel, enabled: Bool) {
        if usesInstallation {
            var draft = value
            draft.isEnabled = enabled
            _ = saveScheduleUI(draft)
            return
        }
        var draft = value
        draft.isEnabled = enabled
        if enabled, draft.isWakeOnly {
            draft.updateWakeOnlyNextOccurrence()
        }
        trackAnalytics(.alarmToggled, parameters: ["enabled": enabled ? "true" : "false"])
        _ = saveScheduleUI(draft)
    }

    @discardableResult
    func saveTonightScheduleDraft(
        _ draft: ScheduleUIModel,
        immediate: Bool = false,
        autoStartSleepSession: Bool = false,
        autoStartUnwind: Bool = false
    ) -> Bool {
        guard permitsPresentation else { return false }
        guard let profileID, let userID else { return false }
        let existing = alarmSchedules.first(where: { $0.id == draft.id })
        let schedule = draft.domainValue(
            profileID: profileID,
            existing: existing,
            sortOrder: existing?.sortOrder ?? 0
        )
        var proposed = alarmSchedules.filter { $0.id != schedule.id }
        proposed.append(schedule)
        if let message = scheduleValidationFeedback(proposed: proposed) {
            feedbackMessage = message
            tonightScheduleSaveState = .failedLocally(scheduleID: schedule.id, message: message)
            return false
        }

        if usesInstallation {
            return saveInstallationSchedules(proposed, id: schedule.id, tonight: true)
        }
        scheduleSaveTasks[schedule.id]?.cancel()
        let token = UUID()
        tonightScheduleSaveToken = token
        scheduleSaveTokens[schedule.id] = token
        tonightScheduleSaveState = .pending(scheduleID: schedule.id)

        let previousTonightID = tonightScheduleID
        tonightScheduleID = schedule.id
        alarmSchedules = proposed.sorted { ($0.sortOrder, $0.createdAt) < ($1.sortOrder, $1.createdAt) }
        updateLegacyScheduleSummary()

        tonightScheduleSaveTask?.cancel()
        tonightScheduleSaveTask = Task { @MainActor [weak self] in
            if !immediate {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard let self else { return }
            defer {
                if self.tonightScheduleSaveToken == token {
                    self.tonightScheduleSaveTask = nil
                    self.tonightScheduleSaveToken = nil
                }
            }
            guard !Task.isCancelled else { return }
            await self.persistTonightSchedule(
                schedule,
                context: ScheduleSaveContext(token: token, profileID: profileID, userID: userID),
                previousSchedule: existing,
                previousTonightID: previousTonightID,
                autoStartSleepSession: autoStartSleepSession,
                autoStartUnwind: autoStartUnwind
            )
        }
        return true
    }

    private func persistTonightSchedule(
        _ schedule: AlarmSchedule,
        context: ScheduleSaveContext,
        previousSchedule: AlarmSchedule?,
        previousTonightID: UUID?,
        autoStartSleepSession: Bool = false,
        autoStartUnwind: Bool = false
    ) async {
        let storedSchedule: AlarmSchedule
        do {
            guard let candidate = try await prepareScheduleForSave(schedule, context: context) else { return }
            let persisted = try await store.saveAlarmSchedule(
                candidate,
                profileID: context.profileID,
                userID: context.userID
            )
            guard isCurrentScheduleSave(schedule.id, context: context) else { return }
            if self.profile?.id == context.profileID,
               self.profile?.onboardingCompletedAt == nil
            {
                self.profile?.onboardingCompletedAt = persisted.updatedAt
            }
            replaceScheduleInMemory(persisted)
            updateLegacyScheduleSummary()
            trackAnalytics(.alarmSaved, parameters: ["enabled": persisted.isEnabled ? "true" : "false"])
            clearSyncQueueWarning(for: persisted.id)
            tonightScheduleSaveState = .savedLocally(
                scheduleID: persisted.id,
                isEnabled: persisted.isEnabled
            )
            setScheduleSuccessBannerIfClear(
                persisted.isEnabled ? "Tonight's alarm saved" : "Tonight's alarm saved (off)"
            )
            storedSchedule = persisted
        } catch let AlarmScheduleSaveError.postCommitSyncQueueFailed(committed, _) {
            guard isCurrentScheduleSave(schedule.id, context: context) else { return }
            replaceScheduleInMemory(committed)
            updateLegacyScheduleSummary()
            trackAnalytics(.alarmSaved, parameters: ["enabled": committed.isEnabled ? "true" : "false"])
            syncQueueReconciliationWarnings[committed.id] = ScheduleReconciliationWarning(
                scheduleID: committed.id,
                scheduleName: committed.name,
                service: .syncQueue,
                message: "\"\(committed.name)\" was saved locally, but sync queuing failed."
            )
            tonightScheduleSaveState = .savedLocally(
                scheduleID: committed.id,
                isEnabled: committed.isEnabled
            )
            feedbackMessage = composedScheduleWarningMessage()
            isShowingScheduleWarning = true
            storedSchedule = committed
        } catch {
            guard isCurrentScheduleSave(schedule.id, context: context) else { return }
            rollbackScheduleEdit(scheduleID: schedule.id, previousSchedule: previousSchedule)
            if previousSchedule == nil, tonightScheduleID == schedule.id {
                tonightScheduleID = previousTonightID
            }
            updateLegacyScheduleSummary()
            let errorMessage = "The schedule could not be saved. Nothing was replaced."
            tonightScheduleSaveState = .failedLocally(scheduleID: schedule.id, message: errorMessage)
            feedbackMessage = errorMessage
            return
        }

        guard isCurrentScheduleSave(schedule.id, context: context) else { return }

        await completeTonightScheduleSave(
            storedSchedule,
            context: context,
            autoStartSleepSession: autoStartSleepSession,
            autoStartUnwind: autoStartUnwind
        )
    }

    private func completeTonightScheduleSave(
        _ storedSchedule: AlarmSchedule,
        context: ScheduleSaveContext,
        autoStartSleepSession: Bool,
        autoStartUnwind: Bool
    ) async {
        if autoStartSleepSession {
            clearIntermediateScheduleRoutes()
            startSleepSession(startAudio: true)
        } else if autoStartUnwind {
            clearIntermediateScheduleRoutes()
            startUnwindSession()
        }

        await refreshScheduleDeviceArtifacts(
            requestPermission: false,
            userID: context.userID,
            profileID: context.profileID
        )
        guard isCurrentScheduleSave(storedSchedule.id, context: context) else { return }
        if !hasOutstandingScheduleWarning {
            setScheduleSuccessBannerIfClear(
                storedSchedule.isEnabled ? "Tonight's alarm saved" : "Tonight's alarm saved (off)"
            )
        }
    }

    func toggleTonightSchedule(enabled: Bool) {
        var draft = tonightScheduleUIModel
        draft.isEnabled = enabled
        if enabled, draft.isWakeOnly {
            draft.updateWakeOnlyNextOccurrence()
        }
        trackAnalytics(.alarmToggled, parameters: ["enabled": enabled ? "true" : "false"])
        saveTonightScheduleDraft(draft, immediate: true)
    }

    func setTonightSchedule(_ schedule: ScheduleUIModel) {
        guard profileID != nil, userID != nil else { return }
        // If the selected schedule is disabled, enable it so it's active tonight
        if !schedule.isEnabled {
            var updated = schedule
            updated.isEnabled = true
            guard saveScheduleUI(updated) else { return }
        } else {
            updateLegacyScheduleSummary()
        }
        tonightScheduleID = schedule.id
        setScheduleSuccessBannerIfClear("\"\(schedule.name)\" set for tonight")
    }

    func flushTonightScheduleSave() {
        guard let task = tonightScheduleSaveTask, !task.isCancelled else { return }
        saveTonightScheduleDraft(tonightScheduleUIModel, immediate: true)
    }

    func deleteScheduleUI(_ value: ScheduleUIModel) {
        if usesInstallation {
            guard alarmSchedules.contains(where: { $0.id == value.id }) else { return }
            _ = saveInstallationSchedules(alarmSchedules.filter { $0.id != value.id }, id: value.id)
            return
        }
        guard let profileID, let userID,
              let targetSchedule = alarmSchedules.first(where: { $0.id == value.id })
        else { return }

        let previousSaveTask = scheduleSaveTasks[value.id]
        previousSaveTask?.cancel()
        if case let .pending(pendingID) = tonightScheduleSaveState, pendingID == value.id {
            tonightScheduleSaveTask?.cancel()
            tonightScheduleSaveToken = nil
        }

        let deleteToken = UUID()
        scheduleSaveTokens[value.id] = deleteToken
        let context = ScheduleSaveContext(token: deleteToken, profileID: profileID, userID: userID)

        Task { @MainActor [weak self] in
            if let previousSaveTask {
                _ = await previousSaveTask.value
            }
            guard let self,
                  self.matchesScheduleEdit(value.id, context: context)
            else { return }

            let currentSchedule = self.alarmSchedules.first(where: { $0.id == value.id }) ?? targetSchedule
            let currentState = self.alarmSchedulingStates[currentSchedule.id]
                ?? AlarmScheduleSchedulingState(scheduleID: currentSchedule.id)
            let cancelState = await self.wakeAlarms.cancel(
                schedule: currentSchedule,
                state: currentState
            )
            guard self.matchesScheduleEdit(value.id, context: context)
            else { return }

            self.alarmSchedulingStates[currentSchedule.id] = cancelState

            if cancelState.systemState == .failed {
                if currentSchedule.isEnabled {
                    await self.persistDisabledScheduleAfterFailedCancellation(currentSchedule, context: context)
                    guard self.matchesScheduleEdit(value.id, context: context)
                    else { return }
                }

                let ringDescription = Self.remainingAlarmRingDescription(for: cancelState)
                self.wakeReconciliationWarnings[currentSchedule.id] = ScheduleReconciliationWarning(
                    scheduleID: currentSchedule.id,
                    scheduleName: currentSchedule.name,
                    service: .wakeAlarmCancellation,
                    message: "\"\(currentSchedule.name)\" could not be deleted because \(ringDescription)"
                        + " could not be cancelled and may still ring. Retry deleting to confirm cancellation."
                )
                self.updateLegacyScheduleSummary()
                self.feedbackMessage = self.composedScheduleWarningMessage()
                self.isShowingScheduleWarning = true
                return
            }

            await self.deleteCancelledSchedule(value.id, context: context)
        }
    }

    private func deleteCancelledSchedule(_ scheduleID: UUID, context: ScheduleSaveContext) async {
        do {
            try await store.deleteAlarmSchedule(id: scheduleID, profileID: context.profileID, userID: context.userID)
            guard matchesScheduleEdit(scheduleID, context: context)
            else { return }
            alarmSchedules.removeAll { $0.id == scheduleID }
            wakeReconciliationWarnings[scheduleID] = nil
            syncQueueReconciliationWarnings[scheduleID] = nil
            alarmSchedulingStates[scheduleID] = nil
            if selectedAlarmScheduleID == scheduleID {
                selectedAlarmScheduleID = nil
            }
            if tonightScheduleID == scheduleID {
                tonightScheduleID = nil
            }
            updateLegacyScheduleSummary()
            await refreshScheduleDeviceArtifacts(
                requestPermission: false,
                userID: context.userID,
                profileID: context.profileID
            )
        } catch {
            guard matchesScheduleEdit(scheduleID, context: context)
            else { return }
            updateLegacyScheduleSummary()
            feedbackMessage = "The schedule could not be deleted."
        }
    }

    private func persistDisabledScheduleAfterFailedCancellation(
        _ schedule: AlarmSchedule,
        context: ScheduleSaveContext
    ) async {
        var disabledSchedule = schedule
        disabledSchedule.isEnabled = false
        disabledSchedule.updatedAt = Date()
        disabledSchedule.revision += 1

        let replacement: AlarmSchedule
        do {
            replacement = try await store.saveAlarmSchedule(
                disabledSchedule,
                profileID: context.profileID,
                userID: context.userID
            )
        } catch let AlarmScheduleSaveError.postCommitSyncQueueFailed(committed, _) {
            replacement = committed
        } catch {
            replacement = disabledSchedule
        }
        guard matchesScheduleEdit(schedule.id, context: context) else { return }
        replaceScheduleInMemory(replacement)
    }

    private static func remainingAlarmRingDescription(for state: AlarmScheduleSchedulingState) -> String {
        switch (state.gentleAlarmID != nil, state.finalAlarmID != nil) {
        case (true, false):
            "its gentle wake alarm"
        case (false, true):
            "its final wake alarm"
        default:
            "its gentle and final wake alarms"
        }
    }

    private func refreshScheduleReminders(requestPermission: Bool) async throws {
        guard settings?.bedtimeRemindersEnabled ?? true else {
            try await reminders.removeAllAppCreatedAlarms()
            return
        }
        reminderAuthorization = requestPermission
            ? try await reminders.requestPermissionAndSchedule(alarmSchedules)
            : try await reminders.updateWithoutPrompt(alarmSchedules)
    }

    private func refreshScheduleDeviceArtifacts(
        requestPermission: Bool,
        userID: UUID? = nil,
        profileID: UUID? = nil,
        surfaceWakeAlarmWarnings: Bool = true
    ) async {
        guard !usesInstallation else { return }
        guard permitsPresentation, !isClosingAccount, pendingOnboardingPlan == .none else { return }
        let expectedUserID = userID ?? self.userID
        let expectedProfileID = profileID ?? self.profileID

        do {
            try await refreshScheduleReminders(requestPermission: requestPermission)
            if self.userID == expectedUserID, self.profileID == expectedProfileID {
                reminderReconciliationWarning = nil
            }
        } catch {
            if self.userID == expectedUserID, self.profileID == expectedProfileID {
                reminderReconciliationWarning = ScheduleReconciliationWarning(
                    scheduleID: nil,
                    scheduleName: nil,
                    service: .reminders,
                    message: "Bedtime reminders are unavailable on this device."
                )
            }
        }

        guard self.userID == expectedUserID, self.profileID == expectedProfileID,
              permitsPresentation, pendingOnboardingPlan == .none
        else { return }

        let currentSchedules = alarmSchedules
        var outcomes: [WakeAlarmSchedulingOutcome] = []
        for schedule in currentSchedules {
            guard !isClosingAccount else { return }
            let current = alarmSchedulingStates[schedule.id]
                ?? AlarmScheduleSchedulingState(scheduleID: schedule.id)
            let reconciled = await wakeAlarms.reconcile(schedule: schedule, state: current)
            guard self.userID == expectedUserID, self.profileID == expectedProfileID else { return }
            alarmSchedulingStates[schedule.id] = reconciled.0
            outcomes.append(reconciled.1)
            updateWakeAlarmWarning(for: schedule, outcome: reconciled.1)
        }

        updateWakeAlarmOutcome(from: outcomes)
        presentScheduleWarnings(surfaceWakeAlarmWarnings: surfaceWakeAlarmWarnings)
    }

    private func presentScheduleWarnings(surfaceWakeAlarmWarnings: Bool) {
        if hasOutstandingScheduleWarning {
            if surfaceWakeAlarmWarnings, launchDestination != .chooseYourPlan {
                feedbackMessage = composedScheduleWarningMessage()
                isShowingScheduleWarning = true
            }
        } else if isShowingScheduleWarning {
            feedbackMessage = nil
            isShowingScheduleWarning = false
        }
    }

    private func updateWakeAlarmOutcome(from outcomes: [WakeAlarmSchedulingOutcome]) {
        if outcomes.contains(.failed) || outcomes.contains(.audioAssetUnavailable) {
            wakeAlarmOutcome = .failed
        } else if outcomes.contains(.denied) {
            wakeAlarmOutcome = .denied
        } else if outcomes.contains(.fallbackScheduled) {
            wakeAlarmOutcome = .fallbackScheduled
        } else if outcomes.contains(.scheduled) {
            wakeAlarmOutcome = .scheduled
        } else {
            wakeAlarmOutcome = .notRequested
        }
    }

    private var hasOutstandingScheduleWarning: Bool {
        !wakeReconciliationWarnings.isEmpty
            || !syncQueueReconciliationWarnings.isEmpty
            || reminderReconciliationWarning != nil
    }

    private func clearSyncQueueWarning(for scheduleID: UUID) {
        syncQueueReconciliationWarnings[scheduleID] = nil
    }

    private func setScheduleSuccessBannerIfClear(_ message: String) {
        guard !hasOutstandingScheduleWarning else {
            if launchDestination != .chooseYourPlan {
                feedbackMessage = composedScheduleWarningMessage()
                isShowingScheduleWarning = true
            }
            return
        }
        isShowingScheduleWarning = false
        feedbackMessage = message
    }

    private func updateWakeAlarmWarning(for schedule: AlarmSchedule, outcome: WakeAlarmSchedulingOutcome) {
        switch outcome {
        case .failed:
            let disabledRole = !schedule.hasFinalWakePlan || !schedule.hasWakeAudioPlan
            let service: ScheduleWarningService = !schedule.isEnabled || disabledRole
                ? .wakeAlarmCancellation : .wakeAlarmScheduling
            let message: String
            if schedule.isEnabled, disabledRole {
                message = "\"\(schedule.name)\" was saved, but the wake alarm changes could not be confirmed."
                    + " An earlier alarm may still ring. Retry saving to update the alarms."
            } else if schedule.isEnabled {
                message = "\"\(schedule.name)\" was saved, but the system could not schedule its wake alarm."
                    + " Please verify permissions and settings."
            } else if let state = alarmSchedulingStates[schedule.id],
                      state.gentleAlarmID != nil || state.finalAlarmID != nil
            {
                let ringDescription = Self.remainingAlarmRingDescription(for: state)
                message = "\"\(schedule.name)\" was saved as Off, but \(ringDescription) could not be cancelled"
                    + " and may still ring."
                    + " Retry saving to confirm cancellation."
            } else {
                message = "\"\(schedule.name)\" was saved as Off, but its system wake alarm could not be cancelled."
                    + " Retry saving to confirm cancellation."
            }
            wakeReconciliationWarnings[schedule.id] = ScheduleReconciliationWarning(
                scheduleID: schedule.id,
                scheduleName: schedule.name,
                service: service,
                message: message
            )
        case .denied:
            wakeReconciliationWarnings[schedule.id] = ScheduleReconciliationWarning(
                scheduleID: schedule.id,
                scheduleName: schedule.name,
                service: .wakeAlarmPermission,
                message: "\"\(schedule.name)\" was saved, but alarm authorization is not granted."
                    + " Enable permissions in Settings so alarms can ring."
            )
        case .fallbackScheduled:
            if schedule.isEnabled {
                wakeReconciliationWarnings[schedule.id] = ScheduleReconciliationWarning(
                    scheduleID: schedule.id,
                    scheduleName: schedule.name,
                    service: .wakeAlarmAudioFallback,
                    message: "\"\(schedule.name)\" was saved, but the selected audio is unavailable on this device."
                        + " Your alarm was scheduled with the default wake sound."
                )
            } else {
                wakeReconciliationWarnings[schedule.id] = nil
            }
        case .audioAssetUnavailable:
            if schedule.isEnabled {
                wakeReconciliationWarnings[schedule.id] = ScheduleReconciliationWarning(
                    scheduleID: schedule.id,
                    scheduleName: schedule.name,
                    service: .wakeAlarmAudioUnavailable,
                    message: "\"\(schedule.name)\" was saved, but no compatible wake alarm sound is available"
                        + " on this device, so no wake alarm was scheduled. Choose an available wake sound"
                        + " in the schedule editor and save again."
                )
            } else {
                wakeReconciliationWarnings[schedule.id] = nil
            }
        case .scheduled, .notRequested:
            wakeReconciliationWarnings[schedule.id] = nil
        }
    }

    private func composedScheduleWarningMessage() -> String? {
        let allScheduleWarnings =
            (Array(wakeReconciliationWarnings.values) + Array(syncQueueReconciliationWarnings.values))
                .sorted { ($0.scheduleName ?? "", $0.message) < ($1.scheduleName ?? "", $1.message) }
        var parts = allScheduleWarnings.map(\.message)
        if let reminderMessage = reminderReconciliationWarning?.message {
            parts.append(reminderMessage)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func rollbackScheduleEdit(scheduleID: UUID, previousSchedule: AlarmSchedule?) {
        if let previousSchedule {
            if let index = alarmSchedules.firstIndex(where: { $0.id == scheduleID }) {
                alarmSchedules[index] = previousSchedule
            } else {
                alarmSchedules.append(previousSchedule)
                alarmSchedules.sort { ($0.sortOrder, $0.createdAt) < ($1.sortOrder, $1.createdAt) }
            }
        } else {
            alarmSchedules.removeAll { $0.id == scheduleID }
        }
    }

    private func updateLegacyScheduleSummary() {
        guard let schedule = tonightSchedule
            ?? alarmSchedules.first(where: { $0.isEnabled && $0.kind == .sleep })
            ?? alarmSchedules.first(where: { $0.isEnabled })
            ?? alarmSchedules.first(where: { $0.kind == .sleep })
            ?? alarmSchedules.first
        else { return }
        sleepSchedule = SleepSchedule(schedule)
    }

    private var installationObscured = false

    private func applyInstallationMedia(_ command: InstallationAudioCommand) {
        guard !installationObscured, launchDestination == .home, let generation = installationGeneration,
              let effects = installation?.effects(for: self),
              let state = try? effects.media(command, generation: generation), permitsPresentation else { return }
        personalClips = state.clips
        recoveryAudioDefault = state.selection
        isRecording = state.recording
        playbackState = state.playback
    }

    func importAudio(from url: URL) {
        if usesInstallation {
            applyInstallationMedia(.importFile(url))
            return
        }
        guard permitsPresentation, let profileID, let userID else { return }
        guard personalClips.count < PersonalAudioPolicy.maximumClipCount else {
            feedbackMessage = PersonalAudioImportError.message(
                for: PersonaAudioValidationError.maximumPersonalAudioClipsReached
            )
            return
        }
        let destination = store
        Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func isCurrentAccount() -> Bool {
                self.permitsPresentation && self.profileID == profileID && self.userID == userID
                    && self.store === destination
            }
            guard isCurrentAccount() else { return }
            do {
                let metadata = try await audioFiles.importClip(
                    from: url,
                    profileID: profileID,
                    clipID: UUID()
                )
                try await PersonalAudioLifecycleCoordinator.persistImported(
                    persistMetadata: {
                        guard isCurrentAccount() else { throw CancellationError() }
                        try await destination.saveClip(metadata, userID: userID)
                    },
                    removeCommittedBytes: {
                        try await self.audioFiles.delete(metadata)
                    }
                )
                guard isCurrentAccount() else { return }
                personalClips.append(metadata)
            } catch {
                guard isCurrentAccount(), !(error is CancellationError) else { return }
                feedbackMessage = PersonalAudioImportError.message(for: error)
            }
        }
    }

    func startRecording() {
        if usesInstallation {
            applyInstallationMedia(.start)
            return
        }
        guard let profileID else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let permission = audioController.microphonePermission()
            let allowed: Bool = if permission == .granted {
                true
            } else if permission == .undetermined {
                await audioController.requestMicrophonePermission()
            } else {
                false
            }
            guard allowed else {
                audioController.deactivateRecordingSession()
                feedbackMessage = "Microphone access is off. You can import audio or continue without recording."
                return
            }
            let clipID = UUID()
            do {
                let url = try await audioFiles.recordingURL(profileID: profileID, clipID: clipID)
                try audioController.startRecording(to: url)
                pendingRecordingClipID = clipID
                isRecording = true
                beginRecordingLimit()
            } catch {
                audioController.deactivateRecordingSession()
                await audioFiles.discardRecording(profileID: profileID, clipID: clipID)
                feedbackMessage = "Recording could not start. Check microphone access and try again."
            }
        }
    }

    func stopAndSaveRecording() {
        if usesInstallation {
            applyInstallationMedia(.save)
            return
        }
        guard let profileID, let userID, let clipID = pendingRecordingClipID else { return }
        let duration = audioController.stopRecording()
        recordingLimitTask?.cancel()
        recordingLimitTask = nil
        isRecording = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let metadata = try await audioFiles.metadataForRecording(
                    profileID: profileID,
                    clipID: clipID,
                    duration: duration
                )
                try await store.saveClip(metadata, userID: userID)
                personalClips.append(metadata)
                pendingRecordingClipID = nil
            } catch {
                await audioFiles.discardRecording(profileID: profileID, clipID: clipID)
                pendingRecordingClipID = nil
                feedbackMessage = "The recording could not be saved."
            }
        }
    }

    func cancelRecording() {
        if usesInstallation {
            applyInstallationMedia(.cancel)
            return
        }
        cancelRecording(reason: nil)
    }

    func handleScenePhase(_ phase: ScenePhase) {
        if usesInstallation {
            guard let installation, installation.current === self else { return }
            if phase == .active {
                handleActiveScenePhase()
            } else {
                installation.obscure()
            }
            return
        }
        if phase == .active {
            handleActiveScenePhase()
        } else if phase == .background {
            hasEnteredBackgroundSinceLaunch = true
            if snoozeFireDate != nil {
                scheduleSnoozeBackupNotification()
            }
            if sleepSessionStartedAt == nil {
                stopForegroundAlarmMonitoring()
            }
        }
        guard RecordingLifecycleBoundary.requiresCancellation(
            isRecording: isRecording,
            sceneIsActive: phase == .active
        ) else { return }
        cancelRecording(
            reason: "Recording stopped when Sleep Paralysis Companion left the foreground. " +
                "No partial recording was kept."
        )
    }

    private func handleActiveScenePhase() {
        if usesInstallation {
            installationObscured = false
            installation?.recheck()
            return
        }
        guard !hasPendingLocalDeletionCleanup, activeDeletionCleanupTask == nil else {
            return
        }
        refreshBedtimeReminderAuthorization()
        if hasEnteredBackgroundSinceLaunch {
            hasEnteredBackgroundSinceLaunch = false
            trackAnalytics(.appOpened, parameters: ["open_type": "foreground"])
        }
        if launchDestination != .loading {
            Task { @MainActor [weak self] in
                await self?.refreshSubscriptionStatus()
            }
        }
        startForegroundAlarmMonitoring()
        checkForegroundAlarmTriggers()
        cancelPendingSnoozeBackupNotification()
        resumeOrTriggerPendingSnooze()
    }

    static let bedtimeReminderDeniedFeedback =
        "Bedtime reminders are off. Allow notifications in iOS Settings, then turn them on here."

    private func refreshBedtimeReminderAuthorization() {
        reminderAuthorizationRefreshGeneration &+= 1
        let generation = reminderAuthorizationRefreshGeneration
        let activeProfileID = profileID
        let activeUserID = userID

        reminderAuthorizationRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let authorization = await reminders.authorizationState()
            guard generation == reminderAuthorizationRefreshGeneration else { return }
            reminderAuthorization = authorization

            guard authorization == .authorized || authorization == .provisional,
                  let activeProfileID,
                  self.profileID == activeProfileID,
                  self.userID == activeUserID,
                  let currentSettings = settings,
                  currentSettings.profileID == activeProfileID
            else { return }

            if feedbackMessage == Self.bedtimeReminderDeniedFeedback {
                feedbackMessage = nil
            }
            guard currentSettings.bedtimeRemindersEnabled else { return }

            let currentSchedules = alarmSchedules.filter { $0.profileID == activeProfileID }
            do {
                _ = try await reminders.updateWithoutPrompt(currentSchedules) { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return self.reminderAuthorizationRefreshGeneration == generation
                            && self.profileID == activeProfileID && self.userID == activeUserID
                            && self.settings?.profileID == activeProfileID
                            && self.settings?.bedtimeRemindersEnabled == true
                    }
                }
            } catch {
                // Keep the saved preference and retry on the next active scene.
            }
        }
    }

    private func resumeOrTriggerPendingSnooze() {
        guard let fireDate = snoozeFireDate else { return }
        if Date() >= fireDate {
            alarmSnoozeTask?.cancel()
            alarmSnoozeTask = nil
            snoozeFireDate = nil
            triggerAlarmRinging(schedule: ringingAlarmSchedule, isSnooze: true)
        } else if alarmSnoozeTask == nil || alarmSnoozeTask?.isCancelled == true {
            let remaining = fireDate.timeIntervalSinceNow
            alarmSnoozeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(remaining))
                guard !Task.isCancelled, let self else { return }
                self.snoozeFireDate = nil
                self.cancelPendingSnoozeBackupNotification()
                self.triggerAlarmRinging(schedule: self.ringingAlarmSchedule, isSnooze: true)
            }
        }
    }

    private func cancelRecording(reason: String?) {
        recordingLimitTask?.cancel()
        recordingLimitTask = nil
        audioController.cancelRecording()
        if let profileID, let clipID = pendingRecordingClipID {
            Task { await audioFiles.discardRecording(profileID: profileID, clipID: clipID) }
        }
        pendingRecordingClipID = nil
        isRecording = false
        if let reason {
            feedbackMessage = reason
        }
    }

    private func beginRecordingLimit() {
        recordingLimitTask?.cancel()
        recordingLimitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(RecoveryAudioController.maximumRecordingDuration))
            guard !Task.isCancelled else { return }
            self?.cancelRecording(reason: "The 3-minute recording limit was reached. No partial recording was kept.")
        }
    }

    func selectPersonalClip(_ clip: PersonalAudioClipMetadata) {
        setAudioDefault(.personalClip(clip.id))
    }

    func selectProvidedAudio(_ item: ProvidedRecoveryAudio) {
        guard item.isBundled else {
            feedbackMessage = "Production Sleep Paralysis Companion audio assets are not bundled in this checkout."
            return
        }
        setAudioDefault(.catalogItem(item.id))
    }

    func deleteClip(_ clip: PersonalAudioClipMetadata) {
        if usesInstallation {
            applyInstallationMedia(.delete(clip))
            return
        }
        guard let profileID, let userID else { return }
        audioController.stopPlayback()
        playbackState = .idle
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await PersonalAudioLifecycleCoordinator.delete(
                    stageBytes: { try await self.audioFiles.stageDeletion(clip) },
                    deleteMetadata: {
                        try await self.store.deleteClip(
                            id: clip.id,
                            profileID: profileID,
                            userID: userID
                        )
                    },
                    restoreMetadata: {
                        try await self.store.saveClip(clip, userID: userID)
                    },
                    commitBytes: { try await self.audioFiles.commitDeletion($0) },
                    rollbackBytes: { try await self.audioFiles.rollbackDeletion($0) }
                )
                try await personalAlarmAudioPreparer.removePreparedClip(clipID: clip.id)
                personalClips.removeAll { $0.id == clip.id }
                for index in alarmSchedules.indices {
                    guard case let .personal(clipID)? = alarmSchedules[index].wakeAudio?.reference,
                          clipID == clip.id
                    else { continue }
                    var affected = alarmSchedules[index]
                    affected.wakeAudio?.localFileName = nil
                    affected.wakeAudio?.availability = .unavailableOnThisDevice
                    affected.updatedAt = Date()
                    affected.revision += 1
                    let saved = try await store.saveAlarmSchedule(
                        affected,
                        profileID: profileID,
                        userID: userID
                    )
                    alarmSchedules[index] = saved
                }
                await refreshScheduleDeviceArtifacts(requestPermission: false, userID: userID, profileID: profileID)
                if recoveryAudioDefault == .personalClip(clip.id) {
                    recoveryAudioDefault = nil
                }
            } catch {
                feedbackMessage = "The clip could not be deleted completely."
            }
        }
    }

    func prepareAudioExport(_ clip: PersonalAudioClipMetadata) {
        if usesInstallation {
            applyInstallationMedia(.share(clip))
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                audioExportURL = try await audioFiles.protectedExportURL(for: clip)
            } catch {
                feedbackMessage = "The protected temporary audio export could not be created."
            }
        }
    }

    func cleanupAudioExport() {
        if usesInstallation {
            applyInstallationMedia(.cleanup)
            return
        }
        guard let audioExportURL else { return }
        Task { await audioFiles.removeTemporaryExport(audioExportURL) }
        self.audioExportURL = nil
    }

    func play(_ clip: PersonalAudioClipMetadata, fallbackToSecondSleep: Bool = false) {
        if usesInstallation {
            applyInstallationMedia(.play(clip))
            return
        }
        catalogPlaybackTask?.cancel()
        catalogPlaybackTask = nil
        selectedCatalogAsset = nil
        catalogAudioPlayer.stop()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let url = try await audioFiles.existingURL(for: clip)
                try audioController.play(url: url, identifier: clip.id.uuidString)
                playbackState = audioController.playbackState
                updateSleepSessionLiveActivityForPlayback()
                trackAnalytics(.recordingPlayed, parameters: ["source": "personal"])
            } catch {
                if fallbackToSecondSleep {
                    playCalmingSecondSleepAudio()
                } else {
                    audioController.showVisualFallback()
                    playbackState = .visualFallback
                    updateSleepSessionLiveActivityForPlayback()
                }
            }
        }
    }

    func selectCatalogAsset(_ asset: CatalogAudioAsset) {
        guard !usesInstallation else { return }
        selectedCatalogAsset = asset
    }

    func playCatalogAsset(_ asset: CatalogAudioAsset) {
        if usesInstallation {
            applyInstallationMedia(.catalog(asset))
            return
        }
        catalogPlaybackTask?.cancel()
        catalogPlaybackTask = nil
        selectedCatalogAsset = asset
        if audioController.playbackState != .idle {
            audioController.stopPlayback()
        }

        #if DEBUG
            if !allowsRealCatalogPlaybackInTests,
               ProcessInfo.processInfo.environment["SPC_UI_TEST_CATALOG_SCENARIO"] != nil
               || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
               || NSClassFromString("XCTestCase") != nil
            {
                playbackState = .playing(asset.id)
                updateSleepSessionLiveActivityForPlayback()
                trackRecordingPlayed(source: "catalog", assetID: asset.id, category: asset.category.rawValue)
                return
            }
        #endif

        if asset.delivery == .bundled,
           let resourceName = asset.bundledResourceName,
           let bundledURL = SystemAudioAssets.bundledURL(for: resourceName)
        {
            catalogAudioPlayer.play(url: bundledURL, assetID: asset.id, streaming: false)
            if case .failed = catalogAudioPlayer.state {
                playbackState = .visualFallback
            } else {
                playbackState = .playing(asset.id)
                trackRecordingPlayed(source: "catalog", assetID: asset.id, category: asset.category.rawValue)
            }
            updateSleepSessionLiveActivityForPlayback()
            let service = catalogAudioService
            let networkAvailable = isCatalogNetworkAvailable
            catalogPlaybackTask = Task {
                _ = try? await service.fullPlaybackURL(for: asset, networkAvailable: networkAvailable)
            }
            return
        }

        catalogPlaybackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let url = try await catalogAudioService.fullPlaybackURL(
                    for: asset,
                    networkAvailable: isCatalogNetworkAvailable
                )
                guard !Task.isCancelled, self.selectedCatalogAsset?.id == asset.id else { return }
                let isStreaming = !url.isFileURL
                catalogAudioPlayer.play(url: url, assetID: asset.id, streaming: isStreaming)
                if case .failed = catalogAudioPlayer.state {
                    playbackState = .visualFallback
                } else {
                    playbackState = .playing(asset.id)
                    trackRecordingPlayed(source: "catalog", assetID: asset.id, category: asset.category.rawValue)
                }
                updateSleepSessionLiveActivityForPlayback()
            } catch {
                guard !Task.isCancelled, self.selectedCatalogAsset?.id == asset.id else { return }
                playbackState = .visualFallback
                updateSleepSessionLiveActivityForPlayback()
                handleCatalogPlaybackError(error)
            }
        }
    }

    private func handleCatalogPlaybackError(_ error: any Error) {
        #if DEBUG
            let isTesting = !allowsRealCatalogPlaybackInTests
                && (ProcessInfo.processInfo.environment["SPC_UI_TEST_CATALOG_SCENARIO"] != nil
                    || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                    || NSClassFromString("XCTestCase") != nil)
            guard !isTesting else { return }
        #endif
        if case CatalogAudioBoundaryError.offline = error {
            feedbackMessage = "This audio is unavailable offline. Download it for offline listening."
        } else {
            feedbackMessage = "Could not play audio. Please check your connection."
        }
    }

    func togglePlayback() {
        guard !usesInstallation else { return }
        if let selectedCatalogAsset {
            switch playbackState {
            case .playing:
                catalogAudioPlayer.pause()
                playbackState = .paused(selectedCatalogAsset.id)
            case .paused:
                catalogAudioPlayer.resume()
                playbackState = .playing(selectedCatalogAsset.id)
            default:
                switch catalogAudioPlayer.state {
                case .playing, .streaming:
                    catalogAudioPlayer.pause()
                    playbackState = .paused(selectedCatalogAsset.id)
                case .paused:
                    catalogAudioPlayer.resume()
                    playbackState = .playing(selectedCatalogAsset.id)
                default:
                    playCatalogAsset(selectedCatalogAsset)
                }
            }
            updateSleepSessionLiveActivityForPlayback()
            return
        }

        audioController.togglePause()
        playbackState = audioController.playbackState
        updateSleepSessionLiveActivityForPlayback()
    }

    var activeTrackTitle: String {
        if let selectedCatalogAsset {
            if selectedCatalogAsset.id == "second-sleep" {
                return "Calming Second Sleep"
            }
            return selectedCatalogAsset.title
        }
        if case let .playing(id) = playbackState {
            if id == "quick-unwind" {
                return "Quick Unwind"
            }
            if id == "slow-unwind" {
                return "Slow Unwind"
            }
            if id == "second-sleep" {
                return "Calming Second Sleep"
            }
        }
        if case let .paused(id) = playbackState {
            if id == "quick-unwind" {
                return "Quick Unwind"
            }
            if id == "slow-unwind" {
                return "Slow Unwind"
            }
            if id == "second-sleep" {
                return "Calming Second Sleep"
            }
        }
        if case let .personalClip(id) = recoveryAudioDefault,
           personalClips.contains(where: { $0.id == id })
        {
            return "Personal Voice Guide"
        }
        if case let .catalogItem(id) = recoveryAudioDefault,
           let item = providedAudio.first(where: { $0.id == id })
        {
            return item.title
        }
        if !personalClips.isEmpty {
            return "Personal Voice Guide"
        }
        return "Quick Unwind"
    }

    var activeTrackSubtitle: String {
        if let selectedCatalogAsset {
            if selectedCatalogAsset.id == "second-sleep" {
                return "Gentle guided recovery session"
            }
            return selectedCatalogAsset.shortDescription
        }
        if case let .playing(id) = playbackState {
            if id == "quick-unwind" {
                return "Settling into restful calmness"
            }
            if id == "slow-unwind" {
                return "Slower transition into sleep"
            }
            if id == "second-sleep" {
                return "Gentle guided recovery session"
            }
        }
        if case let .paused(id) = playbackState {
            if id == "quick-unwind" {
                return "Settling into restful calmness"
            }
            if id == "slow-unwind" {
                return "Slower transition into sleep"
            }
            if id == "second-sleep" {
                return "Gentle guided recovery session"
            }
        }
        if case let .personalClip(id) = recoveryAudioDefault,
           personalClips.contains(where: { $0.id == id })
        {
            return "Private recording on this device"
        }
        if case let .catalogItem(id) = recoveryAudioDefault,
           let item = providedAudio.first(where: { $0.id == id })
        {
            return item.detail
        }
        if !personalClips.isEmpty {
            return "Private recording on this device"
        }
        return "Calming Grounding Meditation"
    }

    var playbackCurrentTime: TimeInterval {
        if selectedCatalogAsset != nil {
            return catalogAudioPlayer.currentTime
        }
        return audioController.currentTime
    }

    var playbackDuration: TimeInterval {
        if let selectedCatalogAsset {
            let playerDur = catalogAudioPlayer.duration
            if playerDur > 0 {
                return playerDur
            }
            return max(0, Double(selectedCatalogAsset.durationMilliseconds) / 1000.0)
        }
        return audioController.duration
    }

    var isPlaybackBuffering: Bool {
        selectedCatalogAsset != nil ? catalogAudioPlayer.isBuffering : false
    }

    var playbackBufferedProgress: Double {
        selectedCatalogAsset != nil ? catalogAudioPlayer.bufferedProgress : 1.0
    }

    func seekPlayback(to time: TimeInterval) {
        guard !usesInstallation else { return }
        if selectedCatalogAsset != nil {
            catalogAudioPlayer.seek(to: time)
        } else {
            audioController.seek(to: time)
        }
    }

    func skipPlayback(by seconds: TimeInterval) {
        guard !usesInstallation else { return }
        if selectedCatalogAsset != nil {
            catalogAudioPlayer.skip(by: seconds)
        } else {
            audioController.skip(by: seconds)
        }
    }

    func toggleHeroPlayback() {
        guard !usesInstallation else { return }
        switch playbackState {
        case .playing:
            togglePlayback()
        case .paused:
            togglePlayback()
        default:
            if let selectedCatalogAsset {
                playCatalogAsset(selectedCatalogAsset)
            } else {
                playSelectedRecoveryAudio()
            }
        }
    }

    func setSleepTimer(seconds: TimeInterval) {
        guard !usesInstallation else { return }
        sleepTimerTask?.cancel()
        guard seconds > 0 else {
            sleepTimerRemaining = nil
            catalogAudioPlayer.setVolume(1.0)
            return
        }
        var secondsRemaining = seconds
        sleepTimerRemaining = secondsRemaining
        catalogAudioPlayer.setVolume(1.0)

        sleepTimerTask = Task { @MainActor [weak self] in
            while secondsRemaining > 0 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                secondsRemaining -= 1
                self?.sleepTimerRemaining = secondsRemaining

                if secondsRemaining <= 5, let self {
                    let fraction = Float(max(0, secondsRemaining)) / 5.0
                    self.catalogAudioPlayer.setVolume(fraction)
                }
            }
            self?.sleepTimerRemaining = nil
            self?.catalogAudioPlayer.setVolume(0.0)
            self?.stopPlayback()
            self?.catalogAudioPlayer.setVolume(1.0)
        }
    }

    func setSleepTimer(minutes: Int) {
        setSleepTimer(seconds: TimeInterval(minutes * 60))
    }

    func setSleepTimerToEndOfTrack() {
        let duration = playbackDuration > 0 ? playbackDuration : 900
        let remaining = max(1, duration - playbackCurrentTime)
        setSleepTimer(seconds: remaining)
    }

    func cancelSleepTimer() {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerRemaining = nil
        catalogAudioPlayer.setVolume(1.0)
    }

    func stopPlayback() {
        if usesInstallation {
            applyInstallationMedia(.stop)
            return
        }
        catalogPlaybackTask?.cancel()
        catalogPlaybackTask = nil
        cancelSleepTimer()
        audioController.stopPlayback()
        catalogAudioPlayer.stop()
        catalogAudioPlayer.setVolume(1.0)
        playbackState = .idle
        updateSleepSessionLiveActivityForPlayback()
    }

    func sleepTrackDurationText(for asset: CatalogAudioAsset) -> String {
        switch asset.category {
        case .quickUnwind:
            return "15 min"
        case .secondSleep:
            return "6 min"
        case .slowUnwind:
            return "1 hr 15 min"
        default:
            let totalSeconds = max(0, asset.durationMilliseconds / 1000)
            let mins = totalSeconds / 60
            let secs = totalSeconds % 60
            return String(format: "%d:%02d", mins, secs)
        }
    }

    func refreshSleepPlayerCatalogState(networkAvailable: Bool = true) async {
        guard !usesInstallation else { return }
        isCatalogNetworkAvailable = networkAvailable
        do {
            let manifest = try await catalogAudioService.loadCatalog()
            try CatalogAudioManifestValidator.validate(manifest)
            let filtered = manifest.assets.filter {
                $0.category == .quickUnwind || $0.category == .slowUnwind
            }
            if !filtered.isEmpty {
                sleepPlayerTracks = filtered
            }
        } catch {
            if sleepPlayerTracks.isEmpty {
                sleepPlayerTracks = CatalogAudioManifest.bundled.assets.filter {
                    $0.category == .quickUnwind || $0.category == .slowUnwind
                }
            }
        }

        for asset in sleepPlayerTracks {
            if let current = sleepTrackMetadataByID[asset.id],
               current.state == .downloading || current.state == .downloadQueued
            {
                continue
            }
            do {
                let metadata = try await catalogAudioService.state(for: asset, networkAvailable: networkAvailable)
                sleepTrackMetadataByID[asset.id] = metadata
            } catch {
                if sleepTrackMetadataByID[asset.id] == nil {
                    let fallbackState: AudioCacheState = if asset.delivery == .bundled {
                        .availableOffline
                    } else if networkAvailable {
                        .availableRemotely
                    } else {
                        .notAvailable
                    }
                    sleepTrackMetadataByID[asset.id] = AudioCacheMetadata(
                        assetID: asset.id,
                        catalogVersion: asset.contentVersion,
                        state: fallbackState,
                        relativeFileName: nil,
                        verifiedAt: nil,
                        byteCount: Int64(asset.byteCount),
                        progress: asset.delivery == .bundled ? 1 : 0,
                        failureReason: nil,
                        lastAccessedAt: Date()
                    )
                }
            }
        }
    }

    func sleepTrackCacheState(for asset: CatalogAudioAsset, networkAvailable: Bool = true) -> AudioCacheState {
        if asset.delivery == .bundled {
            guard let resourceName = asset.bundledResourceName,
                  SystemAudioAssets.bundledURL(for: resourceName) != nil
            else {
                return .notAvailable
            }
            if let metadata = sleepTrackMetadataByID[asset.id],
               metadata.state == .revoked || metadata.state == .revokedUnavailable
            {
                return metadata.state
            }
            return .availableOffline
        }
        if let metadata = sleepTrackMetadataByID[asset.id] {
            return metadata.state
        }
        return networkAvailable ? .availableRemotely : .notAvailable
    }

    func sleepTrackDownloadProgress(for asset: CatalogAudioAsset) -> Double {
        sleepTrackMetadataByID[asset.id]?.progress ?? 0
    }

    func isSleepTrackDownloaded(_ asset: CatalogAudioAsset) -> Bool {
        if asset.delivery == .bundled {
            if let resourceName = asset.bundledResourceName {
                return SystemAudioAssets.bundledURL(for: resourceName) != nil
            }
            return true
        }
        let state = sleepTrackCacheState(for: asset)
        return state == .availableOffline || state == .verified
    }

    func downloadSleepTrack(_ asset: CatalogAudioAsset) async {
        if usesInstallation {
            applyInstallationMedia(.download(asset))
            return
        }
        guard asset.delivery == .downloadable, activeSleepTrackDownloadTasks[asset.id] == nil else { return }
        if let current = sleepTrackMetadataByID[asset.id],
           current.state == .downloadQueued || current.state == .downloading
        {
            return
        }
        sleepPlayerDownloadError = nil
        sleepTrackMetadataByID[asset.id] = AudioCacheMetadata(
            assetID: asset.id,
            catalogVersion: asset.contentVersion,
            state: .downloadQueued,
            relativeFileName: nil,
            verifiedAt: nil,
            byteCount: 0,
            progress: 0,
            failureReason: nil,
            lastAccessedAt: Date()
        )
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeSleepTrackDownloadTasks[asset.id] = nil }
            do {
                let localURL = try await self.catalogAudioService.download(asset) { [weak self] progress in
                    await MainActor.run {
                        guard let self,
                              !Task.isCancelled,
                              self.activeSleepTrackDownloadTasks[asset.id] != nil
                        else { return }
                        self.sleepTrackMetadataByID[asset.id] = AudioCacheMetadata(
                            assetID: asset.id,
                            catalogVersion: asset.contentVersion,
                            state: .downloading,
                            relativeFileName: nil,
                            verifiedAt: nil,
                            byteCount: progress.bytesReceived,
                            progress: progress.fractionCompleted,
                            failureReason: nil,
                            lastAccessedAt: Date()
                        )
                    }
                }
                guard !Task.isCancelled else { return }
                self.sleepTrackMetadataByID[asset.id] = AudioCacheMetadata(
                    assetID: asset.id,
                    catalogVersion: asset.contentVersion,
                    state: .availableOffline,
                    relativeFileName: nil,
                    verifiedAt: Date(),
                    byteCount: Int64(asset.byteCount),
                    progress: 1,
                    failureReason: nil,
                    lastAccessedAt: Date()
                )
                self.sleepPlayerDownloadError = nil
                self.catalogAudioPlayer.upgradeToLocalFile(url: localURL, assetID: asset.id)
            } catch is CancellationError {
                // Intentional cancellation is handled by cancelSleepTrackDownload without error UI.
            } catch CatalogAudioBoundaryError.interrupted where Task.isCancelled {
                // Transfer cancellation surfaces as .interrupted; keep cancel flow clean.
            } catch {
                guard !Task.isCancelled else { return }
                let errorMessage = "Could not download \(asset.title) for offline listening."
                self.sleepPlayerDownloadError = errorMessage
                self.feedbackMessage = errorMessage
                let failureReason = (error as? CatalogAudioBoundaryError)?.accessibilityReason
                    ?? error.localizedDescription
                self.sleepTrackMetadataByID[asset.id] = AudioCacheMetadata(
                    assetID: asset.id,
                    catalogVersion: asset.contentVersion,
                    state: .downloadFailed,
                    relativeFileName: nil,
                    verifiedAt: nil,
                    byteCount: 0,
                    progress: 0,
                    failureReason: failureReason,
                    lastAccessedAt: Date()
                )
            }
        }
        activeSleepTrackDownloadTasks[asset.id] = task
        await task.value
    }

    func cancelSleepTrackDownload(_ asset: CatalogAudioAsset) {
        guard !usesInstallation else { return }
        guard asset.delivery == .downloadable else { return }
        let task = activeSleepTrackDownloadTasks.removeValue(forKey: asset.id)
        task?.cancel()
        sleepPlayerDownloadError = nil
        let fallbackState: AudioCacheState = isCatalogNetworkAvailable ? .availableRemotely : .notAvailable
        sleepTrackMetadataByID[asset.id] = AudioCacheMetadata(
            assetID: asset.id,
            catalogVersion: asset.contentVersion,
            state: fallbackState,
            relativeFileName: nil,
            verifiedAt: nil,
            byteCount: 0,
            progress: 0,
            failureReason: nil,
            lastAccessedAt: Date()
        )
    }

    func removeSleepTrackDownload(_ asset: CatalogAudioAsset, networkAvailable: Bool = true) async {
        guard !usesInstallation else { return }
        guard asset.delivery == .downloadable else { return }
        activeSleepTrackDownloadTasks.removeValue(forKey: asset.id)?.cancel()
        if catalogAudioPlayer.currentAssetID == asset.id, !catalogAudioPlayer.isStreamingCurrentItem {
            // Stop local file playback before deleting so AVPlayer does not hold a deleted file descriptor.
            catalogPlaybackTask?.cancel()
            catalogPlaybackTask = nil
            catalogAudioPlayer.stop()
            playbackState = .idle
            updateSleepSessionLiveActivityForPlayback()
        }
        do {
            try await catalogAudioService.deleteCachedAudio(asset)
            if let refreshed = try? await catalogAudioService.state(for: asset, networkAvailable: networkAvailable) {
                sleepTrackMetadataByID[asset.id] = refreshed
            } else {
                sleepTrackMetadataByID[asset.id] = AudioCacheMetadata(
                    assetID: asset.id,
                    catalogVersion: asset.contentVersion,
                    state: networkAvailable ? .availableRemotely : .notAvailable,
                    relativeFileName: nil,
                    verifiedAt: nil,
                    byteCount: 0,
                    progress: 0,
                    failureReason: nil,
                    lastAccessedAt: Date()
                )
            }
        } catch {
            feedbackMessage = "Could not remove downloaded audio."
        }
    }

    func syncSleepTrackMetadata(assetID: String, metadata: AudioCacheMetadata) {
        guard !usesInstallation else { return }
        sleepTrackMetadataByID[assetID] = metadata
    }

    func clearSleepPlayerFeedback() {
        sleepPlayerDownloadError = nil
        feedbackMessage = nil
    }

    private func catalogAsset(forID assetID: String) -> CatalogAudioAsset? {
        sleepPlayerTracks.first(where: { $0.id == assetID })
            ?? (selectedCatalogAsset?.id == assetID ? selectedCatalogAsset : nil)
            ?? CatalogAudioManifest.bundled.assets.first(where: { $0.id == assetID })
    }

    #if DEBUG
        func waitForCatalogPlaybackTaskForTesting() async {
            await catalogPlaybackTask?.value
        }

        func setSleepTrackMetadataForTesting(assetID: String, metadata: AudioCacheMetadata) {
            sleepTrackMetadataByID[assetID] = metadata
        }

        func setCatalogAudioServiceForTesting(_ service: any CatalogAudioLibraryServicing) {
            self.catalogAudioService = service
        }
    #endif

    func beginManualGrounding() {
        guard !usesInstallation else { return }
        guard launchDestination == .home else { return }
        if sleepSessionStartedAt == nil {
            startSleepSession(startAudio: false)
        } else {
            presentActiveSleepSession()
        }
        beginSleepSessionGrounding()
    }

    @discardableResult
    private func applyInstallationSleep(_ command: InstallationSleepCommand) -> Bool {
        guard let generation = installationGeneration,
              let state = installation?.effects(for: self)?.sleep(command, generation: generation)
        else { return false }
        reflectInstallationSleep(state)
        return true
    }

    func reflectInstallationSleep(_ state: InstallationSleepState) {
        guard usesInstallation, permitsPresentation else { return }
        if sleepSessionStartedAt == nil, state.startedAt != nil {
            sleepSessionSourceTab = selectedTab
        }
        sleepSessionStartedAt = state.startedAt
        isSleepSessionPresented = state.presented
        if !state.presented {
            selectedTab = sleepSessionSourceTab
        }
        installationAudioStatus = state.status
    }

    private var installationAudioStatus = SleepSessionAudioStatus.ready

    func startSleepSession(startAudio: Bool = false) {
        if usesInstallation {
            applyInstallationSleep(.start(Date(), startAudio))
            return
        }
        guard launchDestination == .home else { return }
        let isNewSession = sleepSessionStartedAt == nil
        sleepSessionSourceTab = selectedTab
        let startedAt = sleepSessionStartedAt ?? Date()
        sleepSessionStartedAt = startedAt
        isSleepSessionPresented = true
        if let profileID {
            defaults.set(startedAt, forKey: Self.sleepSessionStartedAtKey(for: profileID))
        }
        UIApplication.shared.isIdleTimerDisabled = true
        startForegroundAlarmMonitoring()
        if isNewSession {
            trackAnalytics(.sleepSessionStarted, parameters: ["entry": "sleep_session"])
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try sleepSessionLiveActivities.start(startedAt: startedAt)
            } catch {
                feedbackMessage = "Sleep mode started, but its Lock Screen companion is unavailable."
            }
        }

        if startAudio {
            playDefaultSleepAudio()
        }
    }

    func minimizeSleepSession() {
        if usesInstallation {
            applyInstallationSleep(.minimize)
            return
        }
        isSleepSessionPresented = false
        selectedTab = sleepSessionSourceTab
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func presentActiveSleepSession() {
        if usesInstallation {
            applyInstallationSleep(.present)
            return
        }
        guard launchDestination == .home, sleepSessionStartedAt != nil else { return }
        isSleepSessionPresented = true
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func endSleepSession() {
        if usesInstallation {
            applyInstallationSleep(.end)
            return
        }
        if let startedAt = sleepSessionStartedAt {
            let durationSeconds = max(0, Date().timeIntervalSince(startedAt))
            let durationMinutes = Int((durationSeconds / 60.0).rounded())
            trackAnalytics(.sleepSessionEnded, parameters: ["duration_minutes": String(durationMinutes)])
        }
        sleepSessionStartedAt = nil
        isSleepSessionPresented = false
        selectedTab = sleepSessionSourceTab
        if let profileID {
            defaults.removeObject(forKey: Self.sleepSessionStartedAtKey(for: profileID))
        }
        defaults.removeObject(forKey: Self.sleepSessionStartedAtKey)
        UIApplication.shared.isIdleTimerDisabled = false
        stopForegroundAlarmMonitoring()
        stopPlayback()

        Task { @MainActor [weak self] in
            await self?.sleepSessionLiveActivities.end()
        }
    }

    func beginSleepSessionGrounding() {
        if usesInstallation {
            applyInstallationSleep(.audio(.startOrResume, true))
            return
        }
        guard launchDestination == .home, sleepSessionStartedAt != nil else { return }
        playSelectedRecoveryAudio()
    }

    @discardableResult
    func performSleepSessionAudioAction(
        _ action: SleepSessionAudioAction,
        presentSession: Bool
    ) -> Bool {
        if usesInstallation {
            return applyInstallationSleep(.audio(action, presentSession))
        }
        guard launchDestination == .home, sleepSessionStartedAt != nil else { return false }
        if presentSession {
            presentActiveSleepSession()
        }
        switch action {
        case .startOrResume:
            if isRecoveryPlaybackActive, case .paused = playbackState {
                togglePlayback()
            } else {
                beginSleepSessionGrounding()
            }
        case .pause:
            if case .playing = playbackState {
                togglePlayback()
            }
        case .resume:
            if isRecoveryPlaybackActive, case .paused = playbackState {
                togglePlayback()
            } else {
                beginSleepSessionGrounding()
            }
        }
        return true
    }

    var isRecoveryPlaybackActive: Bool {
        switch playbackState {
        case let .playing(id), let .paused(id):
            id == "second-sleep" || personalClips.contains(where: { $0.id.uuidString == id })
        default:
            false
        }
    }

    var sleepSessionAudioStatus: SleepSessionAudioStatus {
        if usesInstallation {
            return installationAudioStatus
        }
        guard isRecoveryPlaybackActive else {
            return .ready
        }
        return switch playbackState {
        case .playing: .playing
        case .paused: .paused
        default: .ready
        }
    }

    var nextUpcomingWakeSchedule: (schedule: AlarmSchedule, date: Date)? {
        var closest: (schedule: AlarmSchedule, date: Date)?
        for schedule in alarmSchedules where schedule.isEnabled {
            if let date = WakeAlarmPlanner.nextWakeDate(for: schedule, after: Date()) {
                if let currentClosest = closest {
                    if date < currentClosest.date {
                        closest = (schedule, date)
                    }
                } else {
                    closest = (schedule, date)
                }
            }
        }
        return closest
    }

    func triggerAlarmRinging(
        schedule: ScheduleUIModel? = nil,
        at date: Date = Date(),
        calendar: Calendar = .current,
        isSnooze: Bool = false
    ) {
        guard !usesInstallation else { return }
        guard !isAlarmRinging else { return }
        let dueSchedule = alarmSchedules.first {
            $0.isEnabled && WakeAlarmPlanner.isWakeAlarmDue(for: $0, at: date, calendar: calendar)
        }
        let targetSchedule = schedule
            ?? dueSchedule.map { ScheduleUIModel($0) }
            ?? scheduleUIModels.first { $0.isEnabled }

        if let targetSchedule, !isSnooze {
            let key = WakeAlarmPlanner.occurrenceMinuteKey(for: targetSchedule.id, at: date, calendar: calendar)
            guard !firedAlarmMinuteKeys.contains(key) else { return }
            firedAlarmMinuteKeys.insert(key)
            if firedAlarmMinuteKeys.count > 200 {
                let year = calendar.component(.year, from: date)
                let month = calendar.component(.month, from: date)
                let day = calendar.component(.day, from: date)
                let todayPrefix = "\(year)-\(month)-\(day)"
                firedAlarmMinuteKeys = firedAlarmMinuteKeys.filter { $0.contains(todayPrefix) }
            }
        }

        isSleepSessionPresented = false
        presentedSheet = nil
        cleanupStructuredExport()
        cleanupAudioExport()

        ringingAlarmSchedule = targetSchedule
        isMorningCheckInPresented = false
        isAlarmRinging = true
        trackAnalytics(.alarmTriggered, parameters: ["is_snooze": isSnooze ? "true" : "false"])

        let domainSchedule = targetSchedule.flatMap { ts in alarmSchedules.first(where: { $0.id == ts.id }) }
        let audioURL = resolveAlarmPlaybackURL(target: targetSchedule, domain: domainSchedule)

        if let audioURL {
            do {
                try audioController.playAlarm(url: audioURL, identifier: "alarm-ringing")
                playbackState = audioController.playbackState
            } catch {
                let defaultURL = SystemAudioAssets.alarmAudioURL(for: SystemAudioAssets.defaultAlarmFileName)
                    ?? SystemAudioAssets.bundledURL(for: SystemAudioAssets.defaultAlarmFileName)
                if let defaultURL, defaultURL != audioURL {
                    do {
                        try audioController.playAlarm(url: defaultURL, identifier: "alarm-ringing")
                        playbackState = audioController.playbackState
                        return
                    } catch {
                        // Fallback also failed
                    }
                }
                audioController.showVisualFallback()
                playbackState = .visualFallback
            }
        } else {
            audioController.showVisualFallback()
            playbackState = .visualFallback
        }
    }

    private func resolveDomainAlarmAudioURL(_ domainAudio: AlarmAudioSelection) -> URL? {
        switch domainAudio.reference {
        case let .bundled(resourceName):
            let fileName = domainAudio.localFileName ?? resourceName
            return SystemAudioAssets.alarmAudioURL(for: fileName)
        case .catalog:
            if let fileName = domainAudio.localFileName {
                return SystemAudioAssets.alarmAudioURL(for: fileName)
            }
            return nil
        case let .personal(clipID):
            let fileName = domainAudio.localFileName ?? PersonalAlarmAudioContract.fileName(for: clipID)
            return SystemAudioAssets.localURL(for: fileName)
        }
    }

    private func resolveUIAlarmAudioURL(_ uiAudio: ScheduleUIAudioSelection) -> URL? {
        switch uiAudio {
        case let .bundled(id, _):
            let isDefault = id == SystemAudioAssets.defaultAlarmAssetID
                || id == SystemAudioAssets.defaultAlarmFileName
            let fileName = isDefault
                ? SystemAudioAssets.defaultAlarmFileName
                : (id.hasSuffix(".caf") ? id : "\(id).caf")
            return SystemAudioAssets.alarmAudioURL(for: fileName)
        case let .catalog(id, _, isAvailable):
            guard isAvailable else { return nil }
            let fileName = AlarmSoundSelectionStore.selectedAlarmAssetID() == id
                ? AlarmSoundSelectionStore.selectedAlarmSoundFileName()
                : nil
            if let fileName, let url = SystemAudioAssets.alarmAudioURL(for: fileName) {
                return url
            }
            if let asset = CatalogAudioManifest.bundled.assets.first(where: { $0.id == id }),
               let soundName = asset.systemSoundFileName
            {
                return SystemAudioAssets.alarmAudioURL(for: soundName)
            }
            return nil
        case let .personal(clipID, _, isAvailable):
            guard isAvailable else { return nil }
            let fileName = PersonalAlarmAudioContract.fileName(for: clipID)
            return SystemAudioAssets.localURL(for: fileName)
        case .unavailable:
            return nil
        }
    }

    func resolveAlarmPlaybackURL(
        target: ScheduleUIModel?,
        domain: AlarmSchedule?
    ) -> URL? {
        guard !usesInstallation else { return nil }
        if let domainAudio = domain?.wakeAudio,
           let url = resolveDomainAlarmAudioURL(domainAudio)
        {
            return url
        }

        if let uiAudio = target?.wakeAudio,
           let url = resolveUIAlarmAudioURL(uiAudio)
        {
            return url
        }

        return SystemAudioAssets.alarmAudioURL(for: SystemAudioAssets.defaultAlarmFileName)
            ?? SystemAudioAssets.bundledURL(for: SystemAudioAssets.defaultAlarmFileName)
    }

    nonisolated static let snoozeBackupNotificationIdentifier = "sleepcompanion.alarm.snooze.backup"

    func scheduleSnoozeBackupNotification() {
        guard !usesInstallation else { return }
        guard let fireDate = snoozeFireDate else { return }
        let remainingSeconds = fireDate.timeIntervalSinceNow
        guard remainingSeconds > 0 else { return }

        let content = UNMutableNotificationContent()
        content.title = ringingAlarmSchedule?.name.isEmpty == false
            ? (ringingAlarmSchedule?.name ?? "Wake up")
            : "Wake up"
        content.body = "Your snooze alarm is ringing."
        let soundName = UNNotificationSoundName(rawValue: SystemAudioAssets.defaultNotificationFileName)
        content.sound = UNNotificationSound(named: soundName)

        let trigger = UNTimeIntervalNotificationTrigger(
            timeInterval: max(1, remainingSeconds),
            repeats: false
        )
        let request = UNNotificationRequest(
            identifier: Self.snoozeBackupNotificationIdentifier,
            content: content,
            trigger: trigger
        )
        UNUserNotificationCenter.current().add(request)
    }

    nonisolated func cancelPendingSnoozeBackupNotification() {
        guard !usesInstallation else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(
            withIdentifiers: [Self.snoozeBackupNotificationIdentifier]
        )
    }

    func snoozeAlarm(minutes: Int? = nil) {
        guard !usesInstallation else { return }
        audioController.stopPlayback()
        playbackState = .idle
        isAlarmRinging = false
        isMorningCheckInPresented = false

        let duration = minutes ?? ringingAlarmSchedule?.snoozeMinutes ?? 10
        let fireDate = Date().addingTimeInterval(TimeInterval(duration * 60))
        snoozeFireDate = fireDate
        trackAnalytics(.alarmSnoozed, parameters: [:])

        alarmSnoozeTask?.cancel()
        alarmSnoozeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration * 60))
            guard !Task.isCancelled, let self else { return }
            self.snoozeFireDate = nil
            self.cancelPendingSnoozeBackupNotification()
            self.triggerAlarmRinging(schedule: self.ringingAlarmSchedule, isSnooze: true)
        }
    }

    func stopAlarm() {
        guard !usesInstallation else { return }
        alarmSnoozeTask?.cancel()
        alarmSnoozeTask = nil
        snoozeFireDate = nil
        cancelPendingSnoozeBackupNotification()
        audioController.stopPlayback()
        playbackState = .idle
        let canPresentCheckIn = checkAccess(for: .checkInHistory)
        withAnimation(.easeInOut(duration: 0.35)) {
            isAlarmRinging = false
            isMorningCheckInPresented = canPresentCheckIn
        }
        ringingAlarmSchedule = nil
        trackAnalytics(.alarmStopped, parameters: [:])
        if isSleepSessionPresented || sleepSessionStartedAt != nil {
            endSleepSession()
        }

        if canPresentCheckIn {
            // Stopping alarm immediately presents the morning questionnaire for entitled users
            selectedTab = .sleep
        }
    }

    func startForegroundAlarmMonitoring() {
        guard !usesInstallation else { return }
        guard foregroundAlarmMonitorTask == nil else { return }
        foregroundAlarmMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.checkForegroundAlarmTriggers()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func stopForegroundAlarmMonitoring() {
        foregroundAlarmMonitorTask?.cancel()
        foregroundAlarmMonitorTask = nil
    }

    func checkForegroundAlarmTriggers(at date: Date = Date(), calendar: Calendar = .current) {
        guard !usesInstallation else { return }
        guard !isAlarmRinging else { return }
        for schedule in alarmSchedules where schedule.isEnabled {
            if WakeAlarmPlanner.isWakeAlarmDue(for: schedule, at: date, calendar: calendar) {
                let key = WakeAlarmPlanner.occurrenceMinuteKey(for: schedule.id, at: date, calendar: calendar)
                guard !firedAlarmMinuteKeys.contains(key) else { continue }
                triggerAlarmRinging(schedule: ScheduleUIModel(schedule), at: date, calendar: calendar)
                break
            }
        }
    }

    func playDefaultSleepAudio() {
        guard !usesInstallation else { return }
        let defaultSleep = settings?.defaultSleepSupport ?? .quickSleep
        let trackID = defaultSleep == .longSleepAid ? "slow-unwind" : "quick-unwind"

        if case let .paused(id) = playbackState, id == "quick-unwind" || id == "slow-unwind" {
            catalogAudioPlayer.resume()
            playbackState = .playing(id)
            if selectedCatalogAsset?.id != id {
                selectedCatalogAsset = CatalogAudioManifest.bundled.assets.first(where: { $0.id == id })
            }
            updateSleepSessionLiveActivityForPlayback()
            return
        }

        let isUnwindActive = switch playbackState {
        case let .playing(id), let .paused(id):
            id == "quick-unwind" || id == "slow-unwind"
        default:
            false
        }

        if !isUnwindActive {
            if let asset = CatalogAudioManifest.bundled.assets.first(where: { $0.id == trackID }) {
                playCatalogAsset(asset)
            }
        }
    }

    func startUnwindSession() {
        guard !usesInstallation else { return }
        guard launchDestination == .home else { return }
        let isNewSession = sleepSessionStartedAt == nil
        isSleepSessionPresented = false
        let startedAt = sleepSessionStartedAt ?? Date()
        sleepSessionStartedAt = startedAt
        if let profileID {
            defaults.set(startedAt, forKey: Self.sleepSessionStartedAtKey(for: profileID))
        }
        startForegroundAlarmMonitoring()
        if isNewSession {
            trackAnalytics(.sleepSessionStarted, parameters: ["entry": "unwind_player"])
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            try? sleepSessionLiveActivities.start(startedAt: startedAt)
        }

        playDefaultSleepAudio()
        if !path.contains(.audioPlayer) {
            open(.audioPlayer)
        }
    }

    func playCalmingSecondSleepAudio() {
        guard !usesInstallation else { return }
        if let secondSleep = CatalogAudioManifest.bundled.assets.first(where: { $0.id == "second-sleep" }) {
            playCatalogAsset(secondSleep)
            return
        }
        if let selectedCatalogAsset, selectedCatalogAsset.id == "second-sleep" {
            playCatalogAsset(selectedCatalogAsset)
            return
        }
        if let quickUnwind = CatalogAudioManifest.bundled.assets.first(where: { $0.id == "quick-unwind" }) {
            playCatalogAsset(quickUnwind)
            return
        }
        audioController.showVisualFallback()
        playbackState = .visualFallback
        updateSleepSessionLiveActivityForPlayback()
    }

    func playSelectedRecoveryAudio() {
        if usesInstallation {
            applyInstallationMedia(.recover)
            return
        }
        let postSupport = settings?.defaultPostEpisodeSupport ?? .calmingAudio
        switch postSupport {
        case .partnerVoice:
            if case let .personalClip(id) = recoveryAudioDefault,
               let clip = personalClips.first(where: { $0.id == id && $0.availability == .ready })
            {
                play(clip, fallbackToSecondSleep: true)
                return
            } else if let firstClip = personalClips.first(where: { $0.availability == .ready }) {
                play(firstClip, fallbackToSecondSleep: true)
                return
            }
            playCalmingSecondSleepAudio()

        case .calmingAudio, .quickSleep, .longSleepAid:
            playCalmingSecondSleepAudio()

        case .callPartner:
            isSleepSessionPresented = false
            if let contact = partnerContact,
               let phoneURL = contact.phoneURL
            {
                UIApplication.shared.open(phoneURL)
            } else {
                open(.defaultSettings)
                feedbackMessage = "Add a partner phone number in Settings to use Call Partner."
            }
        }
    }

    private func updateSleepSessionLiveActivityForPlayback() {
        guard !usesInstallation else { return }
        guard sleepSessionStartedAt != nil else { return }
        let status = sleepSessionAudioStatus
        Task { @MainActor [weak self] in
            await self?.sleepSessionLiveActivities.update(audioStatus: status)
        }
    }

    @discardableResult
    func requestManualGrounding() -> Bool {
        guard !usesInstallation else { return false }
        guard launchDestination == .home else { return false }
        beginManualGrounding()
        return true
    }

    @discardableResult
    func requestSleepSessionAudioAction(_ action: SleepSessionAudioAction) -> Bool {
        guard !usesInstallation else { return false }
        if sleepSessionStartedAt != nil {
            return performSleepSessionAudioAction(action, presentSession: true)
        }
        guard action == .startOrResume else { return false }
        return requestManualGrounding()
    }

    private func handleSleepSessionIntent(
        _ action: SleepSessionAudioAction,
        presentSession: Bool
    ) async -> Bool {
        if launchDestination == .loading {
            if activationTask == nil {
                activate()
            }
            await activationTask?.value
        }
        if presentSession {
            return requestSleepSessionAudioAction(action)
        }
        return performSleepSessionAudioAction(action, presentSession: false)
    }

    var todayCheckIn: SubmittedCheckIn? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: Date())
        return checkIns.first { $0.reportedForLocalDate == today && $0.deletedAt == nil }
    }

    @discardableResult
    func submitCheckIn(_ form: MorningCheckInForm, editing: SubmittedCheckIn? = nil) async -> Bool {
        guard let profileID, let occurrence = form.occurrence, form.canSubmit else {
            return false
        }
        let effectiveUserID = userID ?? profileID
        let now = Date()
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let localDate = editing?.reportedForLocalDate ?? formatter.string(from: now)
        if editing == nil,
           checkIns.contains(where: { $0.reportedForLocalDate == localDate && $0.deletedAt == nil })
        {
            feedbackMessage = "You already logged a check-in today. Edit today's check-in instead."
            return false
        }
        let value = SubmittedCheckIn(
            id: editing?.id ?? UUID(),
            profileID: profileID,
            reportedForLocalDate: localDate,
            reportedTimezoneID: TimeZone.current.identifier,
            occurrence: occurrence,
            perceivedIntensity: nil,
            presentState: occurrence == .yes ? form.presentState : nil,
            spcOutcome: occurrence == .yes ? form.spcOutcome : nil,
            postEpisodeSupport: occurrence == .yes ? form.postEpisodeSupport : nil,
            sleepHelpOutcome: occurrence == .no ? form.sleepHelpOutcome : nil,
            note: nil,
            createdAt: editing?.createdAt ?? now,
            updatedAt: now,
            revision: (editing?.revision ?? 0) + 1,
            deletedAt: nil
        )
        do {
            try await store.saveCheckIn(value, userID: effectiveUserID)
            checkIns.removeAll { $0.id == value.id }
            checkIns.insert(value, at: 0)
            trackAnalytics(.dailyCheckInSubmitted, parameters: [
                "occurrence": occurrence.rawValue,
                "is_edit": editing == nil ? "false" : "true",
            ])
            return true
        } catch {
            feedbackMessage = "The check-in could not be saved. Your answers remain on screen."
            return false
        }
    }

    func selectCheckIn(_ value: SubmittedCheckIn) {
        executeGated(capability: .checkInHistory) {
            selectedCheckInID = value.id
            performOpen(.checkInDetail)
        }
    }

    func deleteCheckIn(_ value: SubmittedCheckIn) {
        guard !usesInstallation else { return }
        guard let profileID else { return }
        let effectiveUserID = userID ?? profileID
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await store.deleteCheckIn(value, userID: effectiveUserID)
                checkIns.removeAll { $0.id == value.id }
                path.removeAll { $0 == .checkInDetail }
            } catch {
                feedbackMessage = "The history entry could not be deleted."
            }
        }
    }

    func updateQuestionnaire(
        frequency: EpisodeFrequency,
        feeling: PostEpisodeFeeling,
        context: CalmingPersonContext
    ) {
        guard let existing = persona else { return }
        let now = Date()
        let revised = PersonaAnswerAggregate(
            id: existing.id,
            profileID: existing.profileID,
            accountUserID: existing.accountUserID,
            episodeFrequency: frequency,
            postEpisodeFeeling: feeling,
            calmingPersonContext: context,
            derivedPersona: PersonaRouting.derive(
                episodeFrequency: frequency,
                postEpisodeFeeling: feeling,
                calmingPersonContext: context
            ),
            routingRuleVersion: PersonaRouting.initialRuleVersion,
            calculatedAt: now,
            createdAt: existing.createdAt,
            updatedAt: now,
            revision: existing.revision + 1
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await store.replacePersona(revised)
                persona = revised
                path.removeAll { $0 == .editQuestionnaire }
            } catch {
                feedbackMessage = "The answers were not changed."
            }
        }
    }

    @ObservationIgnored private(set) var installationShare: InstallationShare?
    @ObservationIgnored private(set) var installationWriter: Task<Void, Never>?
    private var installationRequest: UUID?

    private func beginInstallationExport() {
        guard let generation = installationGeneration, let authority = installation?.effects(for: self),
              !installationObscured, launchDestination == .home, installationRequest == nil else { return }
        cleanupStructuredExport()
        let request = UUID()
        installationRequest = request
        installationWriter = Task { @MainActor [weak self] in
            guard let self, self.installationRequest == request, self.permitsPresentation else { return }
            do {
                let share = try await authority.export(generation)
                guard self.installationRequest == request, self.permitsPresentation,
                      self.installationGeneration == generation, let share, share.deliver() != nil else { return }
                self.installationShare = InstallationShare(deliver: { [weak self] in
                    guard let self, self.installationRequest == request, self.permitsPresentation else { return nil }
                    return share.deliver()
                }, remove: { [weak self] in
                    guard let self, self.installationRequest == request, self.permitsPresentation else { return }
                    try share.remove()
                    self.installationShare = nil
                    self.installationRequest = nil
                })
            } catch {
                guard self.installationRequest == request, self.permitsPresentation else { return }
                self.installationRequest = nil
                self.feedbackMessage = "The structured export could not be created."
            }
        }
    }

    func createStructuredExport() {
        if usesInstallation {
            beginInstallationExport()
            return
        }
        guard let requestingProfileID = profileID,
              let requestingUserID = userID,
              launchDestination == .home,
              !hasPendingLocalDeletionCleanup,
              !isDeletionCleanupRunning,
              activeDeletionCleanupTask == nil
        else { return }
        activeStructuredExportTask?.cancel()
        cleanupStructuredExport()
        let exportToken = UUID()
        activeStructuredExportToken = exportToken
        let exportDirectory = structuredExportDirectory
        let versionValue = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
        let version = versionValue as? String ?? "unknown"
        activeStructuredExportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeStructuredExportToken == exportToken {
                    self.activeStructuredExportToken = nil
                    self.activeStructuredExportTask = nil
                }
            }
            do {
                let artifact = try await self.store.export(
                    profileID: requestingProfileID,
                    userID: requestingUserID,
                    appVersion: version,
                    directory: exportDirectory
                )
                guard self.canPublishStructuredExport(
                    token: exportToken,
                    profileID: requestingProfileID,
                    userID: requestingUserID
                ) else {
                    try? await self.store.removeStructuredExport(at: artifact.archiveURL)
                    return
                }
                self.exportURL = artifact.archiveURL
            } catch is CancellationError {
                return
            } catch {
                guard self.canPublishStructuredExport(
                    token: exportToken,
                    profileID: requestingProfileID,
                    userID: requestingUserID
                ) else { return }
                self.feedbackMessage = "The structured export could not be created."
            }
        }
    }

    private func canPublishStructuredExport(token: UUID, profileID: UUID, userID: UUID) -> Bool {
        !Task.isCancelled &&
            activeStructuredExportToken == token &&
            !hasPendingLocalDeletionCleanup &&
            !isDeletionCleanupRunning &&
            activeDeletionCleanupTask == nil &&
            self.profileID == profileID &&
            self.userID == userID &&
            launchDestination == .home
    }

    private func drainAndFenceStructuredExports() async {
        exportURL = nil
        activeStructuredExportToken = nil
        let inFlight = activeStructuredExportTask
        activeStructuredExportTask = nil
        inFlight?.cancel()
        await inFlight?.value
    }

    func cleanupStructuredExport() {
        if usesInstallation {
            try? installationShare?.remove()
            installationRequest = nil
            installationShare = nil
            installationWriter = nil
            return
        }
        guard let exportURL else { return }
        self.exportURL = nil
        Task { try? await store.removeStructuredExport(at: exportURL) }
    }

    func signOut() {
        if usesInstallation {
            installation?.signOut(self)
            return
        }
        if let accountRoot {
            guard accountRoot.current === self, !isClosingAccount, userID != nil else { return }
        }
        signOutSingleProfile()
    }

    private func signOutSingleProfile() {
        guard !hasPendingLocalDeletionCleanup, activeDeletionCleanupTask == nil else { return }
        pendingLaunchRoute = nil
        isClosingAccount = true
        // AUTH-1C: logout owns the session from this synchronous point;
        // an outstanding provider callback that completes later is
        // discarded and cannot resurrect the signed-out session.
        invalidateSignInAttempt()
        if case .processing = authenticationState {
            authenticationState = authentication.isConfigured ? .ready : .configurationRequired
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { isClosingAccount = false }
            let signingOutProfileID = profileID
            let signingOutUserID = userID
            do {
                if accountRoot != nil {
                    try await stopAccountEffects()
                }
                try await authentication.signOut()
            } catch {
                feedbackMessage = "The remote session may still be active. Try signing out again."
                return
            }
            guard profileID == signingOutProfileID, userID == signingOutUserID else { return }
            if accountRoot != nil {
                await cleanupAllStructuredExports()
                let hint = await (try? store.savedAccountEntryHint()) ?? .empty
                clearSessionState()
                replaceSignedOutModel(hint: hint)
                return
            }
            await finishSingleStoreLogout(signingOutProfileID: signingOutProfileID, signingOutUserID: signingOutUserID)
        }
    }

    private func finishSingleStoreLogout(signingOutProfileID: UUID?, signingOutUserID: UUID?) async {
        var reminderCleanupFailed = false
        do {
            try await reminders.removeForSigningOut { [weak self] in
                await MainActor.run {
                    self?.profileID == signingOutProfileID && self?.userID == signingOutUserID
                }
            }
        } catch {
            reminderCleanupFailed = true
        }
        guard profileID == signingOutProfileID, userID == signingOutUserID else { return }
        await cleanupAllStructuredExports()
        guard profileID == signingOutProfileID, userID == signingOutUserID else { return }
        let entryHint = await (try? store.savedAccountEntryHint()) ?? .empty
        guard profileID == signingOutProfileID, userID == signingOutUserID else { return }
        clearSessionState()
        savedAccountEntryHint = entryHint
        launchDestination = .authentication
        if reminderCleanupFailed {
            feedbackMessage = "Signed out, but some bedtime reminders could not be removed. Try again later."
        }
    }

    private func stopAccountEffects() async throws {
        await store.pauseBackgroundSync()
        try? ManualEpisodeActivationStore.live().discardPending()
        backgroundRefreshTask?.cancel()
        await backgroundRefreshTask?.value
        let pending = Array(scheduleSaveTasks.values)
        for task in pending {
            task.cancel()
        }
        tonightScheduleSaveTask?.cancel()
        for task in pending {
            await task.value
        }
        await tonightScheduleSaveTask?.value
        try await removeScheduleEffects(alarmSchedules)
        await sleepSessionLiveActivities.end()
        cleanupAudioExport()
        catalogAudioPlayer.stop()
        alarmSnoozeTask?.cancel()
        cancelPendingSnoozeBackupNotification()
    }

    private func removeScheduleEffects(_ schedules: [AlarmSchedule]) async throws {
        try await reminders.removeForSigningOut { !Task.isCancelled }
        for schedule in schedules {
            try Task.checkCancellation()
            let state = alarmSchedulingStates[schedule.id] ?? AlarmScheduleSchedulingState(scheduleID: schedule.id)
            let result = await wakeAlarms.cancel(schedule: schedule, state: state)
            guard result.systemState != .failed else { throw Phase1ActionError.persistenceFailed }
        }
    }

    private func replaceSignedOutModel(
        hint: SavedAccountEntryHint,
        destination: LaunchDestination = .authentication,
        message: String? = nil
    ) {
        guard let accountRoot, accountRoot.current === self else { return }
        stopForegroundAlarmMonitoring()
        catalogNetworkMonitor?.cancel()
        let replacement = AppModel(
            environment: environment,
            accessPolicy: accessPolicy,
            store: store,
            authentication: authentication,
            subscriptionService: subscriptionService,
            accountDeletionGateway: accountDeletionGateway,
            reminders: reminders,
            wakeAlarms: wakeAlarms,
            catalogAudioConfiguration: catalogAudioConfiguration,
            logger: logger,
            analytics: analytics,
            structuredExportDirectory: structuredExportDirectory,
            defaults: defaults
        )
        replacement.savedAccountEntryHint = hint
        replacement.authenticationState = authentication.isConfigured ? .ready : .configurationRequired
        replacement.launchDestination = destination
        replacement.feedbackMessage = message
        accountRoot.replace(self, with: replacement)
    }

    /// Redundant boolean fence for an unfinished local-deletion cleanup
    /// (AUTH-2.2). Holds no identity, credential, or request ID — the
    /// authoritative target and step progress live in the protected Keychain
    /// record (`SessionKeychainIdentity.deletionCleanupAccount`). A bare
    /// boolean without that record fails closed and never authorizes a wipe.
    static let localDeletionCleanupPendingKey = "spc.localDeletionCleanupPending.v1"

    private var isLocalDeletionCleanupPending: Bool {
        defaults.bool(forKey: Self.localDeletionCleanupPendingKey)
    }

    var hasPendingLocalDeletionCleanup: Bool {
        guard !usesInstallation else { return false }
        return deletionCleanupRecord != nil || hasUnverifiedDeletionCleanupMarker || isLocalDeletionCleanupPending
    }

    private func setLocalDeletionCleanupPending(_ pending: Bool) {
        if pending {
            defaults.set(true, forKey: Self.localDeletionCleanupPendingKey)
        } else {
            defaults.removeObject(forKey: Self.localDeletionCleanupPendingKey)
        }
    }

    enum StartupRecoveryKind: Equatable {
        case sessionLocked
        case storageReadUnavailable
        case localDataUnavailable
    }

    /// Truthful UI model for recoverable-error screens (AUTH-2.2 / AUTH-2.2.1).
    /// Contains zero personal data, emails, or identifiers.
    struct LocalDeletionRecoveryPresentation: Equatable {
        let title: String
        let message: String
        let actionTitle: String?
        let isBusy: Bool
        let systemImage: String
    }

    var localDeletionRecoveryPresentation: LocalDeletionRecoveryPresentation? {
        guard hasPendingLocalDeletionCleanup else { return nil }
        if isDeletionCleanupRunning {
            return LocalDeletionRecoveryPresentation(
                title: "Finishing local deletion",
                message: "Removing remaining data bound to this deletion request. Please wait.",
                actionTitle: "Finishing…",
                isBusy: true,
                systemImage: "trash.circle"
            )
        }
        switch deletionCleanupFailure {
        case .storageLocked:
            let message = if deletionCleanupRecord != nil {
                "Local deletion paused because protected storage could not be read. " +
                    "Unlock your device and try again. Remaining data has not been changed."
            } else {
                "Protected storage could not be read to check an earlier cleanup marker. " +
                    "Unlock your device and try again. Nothing was changed."
            }
            return LocalDeletionRecoveryPresentation(
                title: "Device storage is locked",
                message: message,
                actionTitle: "Try again",
                isBusy: false,
                systemImage: "lock.shield"
            )
        case .ownershipConflict:
            return LocalDeletionRecoveryPresentation(
                title: "Local deletion paused",
                message: "A different or newer sign-in session is saved on this iPhone, so deletion stopped " +
                    "without removing it. Contact support before continuing.",
                actionTitle: nil,
                isBusy: false,
                systemImage: "exclamationmark.shield"
            )
        case .unverifiedLegacyMarker:
            return LocalDeletionRecoveryPresentation(
                title: "Local deletion needs verification",
                message: "An earlier cleanup marker does not record which data was authorized, so nothing " +
                    "was deleted. Contact support before continuing.",
                actionTitle: nil,
                isBusy: false,
                systemImage: "exclamationmark.triangle"
            )
        case .retryableStep, nil:
            let message = if let progress = deletionCleanupRecord?.progress, progress.databaseCompleted {
                "Local records were removed, but the saved sign-in session still needs to be cleared. " +
                    "Try again to finish clearing it."
            } else {
                "Local deletion paused before finishing. Your remaining data stays blocked until cleanup " +
                    "completes. Try again to continue."
            }
            return LocalDeletionRecoveryPresentation(
                title: "Local deletion is unfinished",
                message: message,
                actionTitle: "Try again",
                isBusy: false,
                systemImage: "externaldrive.badge.exclamationmark"
            )
        }
    }

    var recoverableErrorPresentation: LocalDeletionRecoveryPresentation {
        if let deletion = localDeletionRecoveryPresentation {
            return deletion
        }
        switch startupRecoveryKind {
        case .sessionLocked:
            return LocalDeletionRecoveryPresentation(
                title: "Protected session is locked",
                message: "Your protected session is temporarily locked. Unlock your device and tap Try again.",
                actionTitle: "Try again",
                isBusy: false,
                systemImage: "lock.shield"
            )
        case .storageReadUnavailable:
            return LocalDeletionRecoveryPresentation(
                title: "Device storage is locked",
                message: "Protected storage could not be read, so your account state could not be checked. " +
                    "Unlock your device and try again. Nothing was changed.",
                actionTitle: "Try again",
                isBusy: false,
                systemImage: "lock.shield"
            )
        case .localDataUnavailable, nil:
            return LocalDeletionRecoveryPresentation(
                title: "Local data needs attention",
                message: "Your protected local data could not be opened. Nothing was replaced.",
                actionTitle: "Try again",
                isBusy: false,
                systemImage: "externaldrive.badge.exclamationmark"
            )
        }
    }

    private func blockActivationIfLocalDeletionPending() async -> Bool {
        do {
            if let persisted = try await authentication.readDeletionCleanupState() {
                deletionCleanupRecord = persisted
                hasUnverifiedDeletionCleanupMarker = false
                enterPendingDeletionCleanup(
                    failure: persisted.lastFailure ?? .retryableStep,
                    message: "Local data cleanup did not finish. Try again to complete it."
                )
                return true
            }
        } catch {
            if deletionCleanupRecord != nil || isLocalDeletionCleanupPending {
                enterPendingDeletionCleanup(
                    failure: .storageLocked,
                    message: "Protected storage could not be read. Unlock your device and try again."
                )
            } else {
                activationTask?.cancel()
                activationTask = nil
                clearSessionState()
                savedAccountEntryHint = .empty
                deletionCleanupFailure = nil
                startupRecoveryKind = .storageReadUnavailable
                feedbackMessage = "Protected storage could not be read, so your account state could not be checked. " +
                    "Unlock your device and try again. Nothing was changed."
                launchDestination = .recoverableError
            }
            return true
        }
        if isLocalDeletionCleanupPending {
            hasUnverifiedDeletionCleanupMarker = true
            enterPendingDeletionCleanup(
                failure: .unverifiedLegacyMarker,
                message: "An earlier cleanup marker could not be verified. No data was deleted."
            )
            return true
        }
        return false
    }

    func deleteAllLocalData() {
        guard !usesInstallation, permitsPresentation else { return }
        guard let userID, let profileID else { return }
        guard !hasPendingLocalDeletionCleanup, activeDeletionCleanupTask == nil else { return }
        invalidateSignInAttempt()
        if case .processing = authenticationState {
            authenticationState = authentication.isConfigured ? .ready : .configurationRequired
        }
        let token = UUID()
        let requestID = UUID()
        activeDeletionCleanupToken = token
        activeDeletionCleanupRequestID = requestID
        isDeletionCleanupRunning = true
        activeDeletionCleanupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishDeletionCleanupTask(token: token) }
            let record: LocalDeletionCleanupRecord
            do {
                let target = try await authentication.captureDeletionCleanupTarget(
                    userID: userID,
                    profileID: profileID
                )
                let initial = LocalDeletionCleanupRecord(
                    requestID: requestID,
                    target: target,
                    progress: LocalDeletionCleanupProgress(),
                    lastFailure: nil
                )
                try await authentication.writeDeletionCleanupState(initial)
                record = initial
            } catch {
                guard activeDeletionCleanupToken == token else { return }
                feedbackMessage = "Local deletion could not start safely. No data was removed."
                return
            }
            guard activeDeletionCleanupToken == token else { return }
            setLocalDeletionCleanupPending(true)
            deletionCleanupRecord = record
            hasUnverifiedDeletionCleanupMarker = false
            await executeLocalDeletionSteps(record: record, token: token)
        }
    }

    /// Fail-closed entry for an unfinished local-deletion cleanup
    /// (AUTH-2.2). Clears every in-memory private detail — profile,
    /// session, navigation, sheets, playback, deferred work — and leaves
    /// only the truthful recovery state. Preserves single-flight tracking.
    private func enterPendingDeletionCleanup(failure: LocalDeletionFailureKind, message: String) {
        activationTask?.cancel()
        activationTask = nil
        clearSessionState()
        savedAccountEntryHint = .empty
        startupRecoveryKind = nil
        deletionCleanupFailure = failure
        feedbackMessage = message
        launchDestination = .recoverableError
    }

    /// Recoverable-error retry surface (AUTH-2.2). Pending deletion retries
    /// only its originally authorized cleanup steps — it never runs ordinary
    /// restore past this boundary, and refuses unsafe retries on ownership
    /// conflicts or unverified legacy markers.
    func retryRecoverableError(restoredState: String = "") {
        if hasPendingLocalDeletionCleanup {
            retryPendingLocalDeletionCleanup()
        } else {
            if launchDestination == .recoverableError {
                feedbackMessage = nil
            }
            activate(restoredState: restoredState)
        }
    }

    /// Single-flight, request-bound completion of an unfinished local
    /// deletion (AUTH-2.2). Never infers deletion authority from the current
    /// occupant of a credential slot; reads only the protected cleanup record.
    func retryPendingLocalDeletionCleanup() {
        guard hasPendingLocalDeletionCleanup else { return }
        guard activeDeletionCleanupTask == nil else { return }
        guard deletionCleanupFailure != .ownershipConflict,
              deletionCleanupFailure != .unverifiedLegacyMarker
        else { return }
        invalidateSignInAttempt()
        let token = UUID()
        activeDeletionCleanupToken = token
        isDeletionCleanupRunning = true
        activeDeletionCleanupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishDeletionCleanupTask(token: token) }
            let persisted: LocalDeletionCleanupRecord?
            do {
                persisted = try await authentication.readDeletionCleanupState()
            } catch {
                guard activeDeletionCleanupToken == token else { return }
                enterPendingDeletionCleanup(
                    failure: .storageLocked,
                    message: "Protected storage could not be read. Unlock your device and try again."
                )
                return
            }
            guard activeDeletionCleanupToken == token else { return }
            guard let record = persisted else {
                hasUnverifiedDeletionCleanupMarker = true
                enterPendingDeletionCleanup(
                    failure: .unverifiedLegacyMarker,
                    message: "An earlier cleanup marker could not be verified. No data was deleted."
                )
                return
            }
            activeDeletionCleanupRequestID = record.requestID
            deletionCleanupRecord = record
            hasUnverifiedDeletionCleanupMarker = false
            await executeLocalDeletionSteps(record: record, token: token)
        }
    }

    private func finishDeletionCleanupTask(token: UUID) {
        guard activeDeletionCleanupToken == token else { return }
        activeDeletionCleanupTask = nil
        activeDeletionCleanupToken = nil
        activeDeletionCleanupRequestID = nil
        isDeletionCleanupRunning = false
    }

    private func persistDeletionProgress(_ updated: LocalDeletionCleanupRecord, token: UUID) async throws {
        guard activeDeletionCleanupToken == token else { throw CancellationError() }
        try await authentication.writeDeletionCleanupState(updated)
        deletionCleanupRecord = updated
    }

    private func executeLocalDeletionSteps(record initial: LocalDeletionCleanupRecord, token: UUID) async {
        var record = initial
        do {
            if !record.progress.allCompleted {
                try await authentication.validateDeletionCleanupTarget(record.target)
            }
            record = try await performLocalDeletionMediaAndDataSteps(record, token: token)
            record = try await performLocalDeletionAccountSteps(record, token: token)
            try await finalizeLocalDeletion(record, token: token)
        } catch {
            guard activeDeletionCleanupToken == token else { return }
            let failure = Self.classifyDeletionFailure(error)
            var latest = deletionCleanupRecord ?? record
            latest.lastFailure = failure
            try? await authentication.writeDeletionCleanupState(latest)
            deletionCleanupRecord = latest
            let message = Self.deletionFailureMessage(for: failure, progress: latest.progress)
            enterPendingDeletionCleanup(failure: failure, message: message)
        }
    }

    private func performLocalDeletionMediaAndDataSteps(
        _ initial: LocalDeletionCleanupRecord,
        token: UUID
    ) async throws -> LocalDeletionCleanupRecord {
        var record = initial
        if !record.progress.remindersCompleted {
            try await reminders.removeAllAppCreatedAlarms()
            record.progress.remindersCompleted = true
            try await persistDeletionProgress(record, token: token)
        }
        if !record.progress.audioCompleted || !record.progress.databaseCompleted {
            let existingProfileID = try await store.profileID(forAccountUserID: record.target.userID)
            if let existingProfileID, existingProfileID != record.target.profileID {
                throw AuthenticationError.wrongAccount
            }
        }
        if !record.progress.audioCompleted {
            try await audioFiles.deleteAll(profileID: record.target.profileID)
            record.progress.audioCompleted = true
            try await persistDeletionProgress(record, token: token)
        }
        if !record.progress.exportsCompleted {
            await drainAndFenceStructuredExports()
            try await store.removeAllStructuredExports(in: structuredExportDirectory)
            record.progress.exportsCompleted = true
            try await persistDeletionProgress(record, token: token)
        }
        return record
    }

    private func performLocalDeletionAccountSteps(
        _ initial: LocalDeletionCleanupRecord,
        token: UUID
    ) async throws -> LocalDeletionCleanupRecord {
        var record = initial
        if !record.progress.databaseCompleted {
            try await authentication.validateDeletionCleanupTarget(record.target)
            try await store.deleteLocalData(
                expectedUserID: record.target.userID,
                expectedProfileID: record.target.profileID
            )
            record.progress.databaseCompleted = true
            try await persistDeletionProgress(record, token: token)
        }
        if !record.progress.paywallFlagCompleted {
            clearOnboardingPaywallShown(for: record.target.profileID)
            record.progress.paywallFlagCompleted = true
            try await persistDeletionProgress(record, token: token)
        }
        if !record.progress.sessionCompleted {
            try await authentication.clearLocalSessionAfterDeletion(target: record.target)
            record.progress.sessionCompleted = true
            try await persistDeletionProgress(record, token: token)
        }
        return record
    }

    private func finalizeLocalDeletion(_ record: LocalDeletionCleanupRecord, token: UUID) async throws {
        guard activeDeletionCleanupToken == token,
              activeDeletionCleanupRequestID == record.requestID
        else { return }
        setLocalDeletionCleanupPending(false)
        try await authentication.deleteDeletionCleanupState()
        guard activeDeletionCleanupToken == token,
              activeDeletionCleanupRequestID == record.requestID
        else { return }
        deletionCleanupRecord = nil
        deletionCleanupFailure = nil
        startupRecoveryKind = nil
        hasUnverifiedDeletionCleanupMarker = false
        clearSessionState()
        savedAccountEntryHint = .empty
        launchDestination = .splash
        replaceSignedOutModel(hint: .empty, destination: .splash)
    }

    private static func classifyDeletionFailure(_ error: Error) -> LocalDeletionFailureKind {
        if let authError = error as? AuthenticationError {
            switch authError {
            case .wrongAccount, .invalidState:
                return .ownershipConflict
            case .keychainFailure:
                return .storageLocked
            default:
                break
            }
        }
        return .retryableStep
    }

    private static func deletionFailureMessage(
        for failure: LocalDeletionFailureKind,
        progress: LocalDeletionCleanupProgress
    ) -> String {
        switch failure {
        case .storageLocked:
            "Protected storage could not be read. Unlock your device and try again."
        case .ownershipConflict:
            "A different or newer session was found, so deletion paused without removing it."
        case .unverifiedLegacyMarker:
            "An earlier cleanup marker could not be verified. No data was deleted."
        case .retryableStep:
            if progress.databaseCompleted {
                "Local data was removed, but the saved sign-in session could not be cleared."
            } else {
                "Local deletion did not complete. No completion was reported."
            }
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    func deleteRemoteAccount() {
        guard !usesInstallation, permitsPresentation else { return }
        guard let profileID, let userID else { return }
        guard let accountDeletionGateway else {
            feedbackMessage = "Account deletion is unavailable until the secure service is configured."
            return
        }

        let coordinator: AccountDeletionCoordinator
        if let existing = accountDeletionCoordinator {
            coordinator = existing
        } else {
            let localDeletion = AppAccountLocalDataRemover(
                store: store,
                reminders: reminders,
                audioFiles: audioFiles,
                structuredExportDirectory: structuredExportDirectory,
                profileID: profileID,
                userID: userID
            )
            coordinator = AccountDeletionCoordinator(
                remote: accountDeletionGateway,
                localDeletion: localDeletion,
                sessionSignOut: authentication,
                identifier: accountDeletionIdentifier,
                clock: accountDeletionClock
            )
            accountDeletionCoordinator = coordinator
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let reauthenticated: ReauthenticatedSession
                switch await coordinator.state {
                case .failedRecoverable, .reauthenticationRequired:
                    if let pendingAccountDeletionSession {
                        reauthenticated = pendingAccountDeletionSession
                    } else {
                        let fresh = try await authentication.reauthenticateForDeletion()
                        pendingAccountDeletionSession = fresh
                        reauthenticated = fresh
                    }
                default:
                    let fresh = try await authentication.reauthenticateForDeletion()
                    pendingAccountDeletionSession = fresh
                    reauthenticated = fresh
                }
                try await coordinator.deleteAccount(
                    session: reauthenticated.session,
                    reauthentication: reauthenticated.proof,
                    removeLocalData: true
                )
                guard self.userID == userID, self.profileID == profileID else { return }
                accountDeletionState = .completed
                clearSessionState()
                savedAccountEntryHint = .empty
                launchDestination = .splash
                feedbackMessage = AccountDeletionFeedback.completed
                replaceSignedOutModel(hint: .empty, destination: .splash, message: feedbackMessage)
            } catch let error as AuthenticationError {
                guard self.userID == userID, self.profileID == profileID else { return }
                accountDeletionState = await coordinator.state
                feedbackMessage = deletionFeedback(for: error)
            } catch let error as DeletionError {
                guard self.userID == userID, self.profileID == profileID else { return }
                if case .remoteDeletionRejected = error {
                    accountDeletionCoordinator = nil
                    pendingAccountDeletionSession = nil
                }
                accountDeletionState = await coordinator.state
                feedbackMessage = deletionFeedback(for: error)
            } catch {
                guard self.userID == userID, self.profileID == profileID else { return }
                accountDeletionState = await coordinator.state
                feedbackMessage = AccountDeletionFeedback.recoverable
            }
        }
    }

    func open(_ route: AppRoute) {
        guard permitsPresentation else { return }
        guard launchDestination == .home else { return }
        if let capability = requiredCapability(for: route) {
            executeGated(capability: capability) {
                performOpen(route)
            }
            return
        }
        performOpen(route)
    }

    private func requiredCapability(for route: AppRoute) -> ProductCapability? {
        switch route {
        case .curatedAudioLibrary:
            .curatedAudio
        case .audioLibrary:
            .personalAudio
        case .morningCheckIn, .checkInHistory, .checkInDetail:
            .checkInHistory
        default:
            nil
        }
    }

    private func performOpen(_ route: AppRoute) {
        if route == .morningCheckIn {
            isMorningCheckInPresented = true
            selectedTab = .sleep
        }
        path.append(route)
    }

    func openDeepLink(_ url: URL) {
        guard permitsPresentation else { return }
        if usesInstallation {
            // Unscoped system commands cannot acquire the new owner's ticket.
            guard let route = deepLinkResolver.route(for: url) else { return }
            open(route)
            return
        }
        openSingleProfileLink(url)
    }

    private func openSingleProfileLink(_ url: URL) {
        guard !hasPendingLocalDeletionCleanup, activeDeletionCleanupTask == nil else { return }
        if url.scheme?.lowercased() == "spc" {
            let host = url.host?.lowercased()
            if host == "sleep-session" {
                presentActiveSleepSession()
                return
            }
            if host == "grounding" || host == "episode" {
                beginManualGrounding()
                return
            }
            if host == "alarm-ringing" || host == "ring" {
                triggerAlarmRinging()
                return
            }
            if host == "alarm-stop" {
                stopAlarm()
                return
            }
            if host == "alarm-snooze" {
                snoozeAlarm()
                return
            }
        }
        // ASWebAuthenticationSession consumes OAuth callbacks (e.g. spc://auth/callback);
        // unrouted URLs are ignored safely (verified in
        // NavigationStateTests.testOAuthCallbackDeepLinkProducesNoNavigationOrFeedback).
        guard let route = deepLinkResolver.route(for: url) else { return }
        if launchDestination == .loading {
            // Only the latest resolved destination belongs to this activation. Never retain the URL.
            pendingLaunchRoute = PendingLaunchRoute(route: route, profileID: profileID, userID: userID)
        } else {
            open(route)
        }
    }

    func setPath(_ value: [AppRoute]) {
        guard permitsPresentation else { return }
        path = value
    }

    func clearIntermediateScheduleRoutes() {
        let scheduleRoutes: Set<AppRoute> = [.alarmScheduleEditor, .alarmHistory, .sleepSchedule]
        setPath(path.filter { !scheduleRoutes.contains($0) })
    }

    func selectTab(_ value: AppTab) {
        guard permitsPresentation else { return }
        selectedTab = value
        path = []
        if value != .sleep {
            isMorningCheckInPresented = false
        }
    }

    func presentSheet(_ sheet: AppSheet) {
        guard permitsPresentation else { return }
        presentedSheet = sheet
    }

    func dismissSheet() {
        presentedSheet = nil
    }

    func clearFeedback() {
        feedbackMessage = nil
    }

    /// Recheck the preflight profile in the activation transaction.
    private func resume(
        profileID: UUID,
        session: AuthenticationSessionMaterial,
        restoredState: String,
        credentialRecovery: Bool
    ) async throws {
        let snapshot = try await store.resume(
            session: session,
            credentialRecovery: credentialRecovery,
            restoringProfileID: profileID
        )
        try Task.checkCancellation()
        publish(snapshot: snapshot, session: session, restoredState: restoredState)
    }

    /// Publication only: accepted identity, profile state, analytics,
    /// destination, and device refresh. Nothing here runs for a rejected
    /// candidate (AUTH-1B).
    private func publish(
        snapshot: Phase1ResumeSnapshot,
        session: AuthenticationSessionMaterial,
        restoredState: String
    ) {
        if accountRoot != nil {
            AlarmSoundSelectionStore.activate(
                profileID: snapshot.profile.id,
                legacy: store.location.accountFolder == nil
            )
        }
        self.session = session
        userID = session.userID
        profileID = snapshot.profile.id
        identifyAnalytics(userID: session.userID)
        accountAccessState = .signedInMatching
        questionnaireDraft = snapshot.questionnaireDraft
        persona = snapshot.persona
        personalClips = snapshot.clips
        recoveryAudioDefault = snapshot.audioDefault
        alarmSchedules = snapshot.schedules.sorted {
            ($0.sortOrder, $0.createdAt) < ($1.sortOrder, $1.createdAt)
        }
        updateLegacyScheduleSummary()
        checkIns = snapshot.checkIns.sorted { $0.reportedForLocalDate > $1.reportedForLocalDate }
        partnerContact = snapshot.partnerContact
        profile = snapshot.profile
        settings = snapshot.settings
        feedbackMessage = nil

        if let next = snapshot.questionnaireDraft?.firstUnansweredQuestion {
            launchDestination = .question(next)
        } else if snapshot.persona == nil {
            launchDestination = .question(.episodeFrequency)
        } else if snapshot.profile.onboardingCompletedAt == nil {
            launchDestination = .personalAudio
        } else if snapshot.pendingOnboardingPlan != .none {
            resumeOnboardingPlan(snapshot.pendingOnboardingPlan)
        } else {
            launchDestination = .home
            restore(restoredState, profileID: snapshot.profile.id)
            restoreSleepSessionIfNeeded()
        }

        if !usesInstallation {
            observeEntitlementUpdates()
            if accountRoot != nil || subscriptionService is StoreKitSubscriptionService {
                Task { [weak self] in await self?.loadSubscriptionsAndRefreshEntitlements() }
            }
        }

        backgroundRefreshTask?.cancel()
        guard snapshot.pendingOnboardingPlan == .none else { return }
        let expectedUserID = session.userID
        let expectedProfileID = snapshot.profile.id
        backgroundRefreshTask = Task { @MainActor [weak self] in
            guard let self,
                  !Task.isCancelled,
                  self.userID == expectedUserID,
                  self.profileID == expectedProfileID
            else { return }
            await self.refreshScheduleDeviceArtifacts(
                requestPermission: false,
                userID: expectedUserID,
                profileID: expectedProfileID
            )
        }
    }

    private func restoreSleepSessionIfNeeded() {
        guard !usesInstallation, let profileID else { return }
        let persisted = defaults.object(forKey: Self.sleepSessionStartedAtKey(for: profileID)) as? Date
        guard let startedAt = accountRoot == nil ? sleepSessionLiveActivities.activeStartedAt ?? persisted : persisted
        else { return }
        sleepSessionStartedAt = startedAt
        isSleepSessionPresented = true
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func setAudioDefault(_ value: LocalRecoveryAudioDefault) {
        if usesInstallation {
            applyInstallationMedia(.select(value))
            return
        }
        guard let profileID, let userID else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await store.setAudioDefault(
                    value,
                    profileID: profileID,
                    userID: userID
                )
                recoveryAudioDefault = value
            } catch {
                feedbackMessage = "That audio choice is not available."
            }
        }
    }

    private func restore(_ value: String, profileID: UUID) {
        guard permitsPresentation, let envelope = restorationCodec.decode(value, profileID: profileID),
              envelope.generation == installationGeneration
        else {
            resetNavigation()
            return
        }
        selectedTab = envelope.selectedTab
        path = envelope.path
        presentedSheet = usesInstallation ? nil : envelope.sheet
        if path.last == .morningCheckIn {
            path.removeLast()
            isMorningCheckInPresented = true
            selectedTab = .sleep
        }
    }

    private func resetNavigation() {
        selectedTab = .sleep
        path = []
        presentedSheet = nil
        isMorningCheckInPresented = false
    }

    static let sleepSessionStartedAtKey = "spc.sleepSession.startedAt.v1"

    static func sleepSessionStartedAtKey(for profileID: UUID) -> String {
        "\(sleepSessionStartedAtKey).\(profileID.uuidString)"
    }

    private func clearSessionState() {
        if accountRoot?.current === self {
            AlarmSoundSelectionStore.deactivate()
        }
        installationGeneration = nil
        // Clearing the session takes ownership from any outstanding
        // interactive attempt (AUTH-1D): deletion paths reach here without
        // passing through signOut/activate entry guards, so a late provider
        // result must not resurrect a session or recreate a profile.
        invalidateSignInAttempt()
        authenticationState = authentication.isConfigured ? .ready : .configurationRequired
        feedbackMessage = nil
        pendingLaunchRoute = nil
        identifyAnalytics(userID: nil)
        activationTask?.cancel()
        activationTask = nil
        entitlementUpdatesTask?.cancel()
        entitlementUpdatesTask = nil
        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = nil
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        recordingLimitTask?.cancel()
        recordingLimitTask = nil
        catalogPlaybackTask?.cancel()
        catalogPlaybackTask = nil
        for task in activeSleepTrackDownloadTasks.values {
            task.cancel()
        }
        activeSleepTrackDownloadTasks.removeAll()
        isPaywallPresented = false
        paywallSessionID = nil
        paywallSource = "manual"
        purchaseErrorMessage = nil
        purchasePendingMessage = nil
        isPurchasing = false
        isRestoring = false
        subscriptionEntitlement = .inactive
        availableProducts = []
        subscriptionGroupID = nil
        if usesInstallation {
            hasTrackedColdOpen = false
            hasEnteredBackgroundSinceLaunch = false
            sleepSessionStartedAt = nil
            installationAudioStatus = .ready
        } else if sleepSessionStartedAt != nil {
            endSleepSession()
        }
        if usesInstallation {
            isRecording = false
            installationShare = nil
        } else {
            cancelRecording(reason: nil)
        }
        session = nil
        accountDeletionCoordinator = nil
        pendingAccountDeletionSession = nil
        pendingOnboardingPlan = .none
        isCompletingPlan = false
        userID = nil
        profileID = nil
        profile = nil
        settings = nil
        questionnaireDraft = nil
        persona = nil
        personalClips = []
        recoveryAudioDefault = nil
        alarmSchedules = []
        selectedAlarmScheduleID = nil
        tonightScheduleID = nil
        sleepTabDraft = nil
        sleepTabLastSyncedSchedule = nil
        alarmSchedulingStates = [:]
        tonightScheduleSaveTask?.cancel()
        tonightScheduleSaveTask = nil
        tonightScheduleSaveToken = nil
        for task in scheduleSaveTasks.values {
            task.cancel()
        }
        scheduleSaveTasks = [:]
        scheduleSaveTokens = [:]
        wakeReconciliationWarnings = [:]
        syncQueueReconciliationWarnings = [:]
        reminderReconciliationWarning = nil
        tonightScheduleSaveState = .idle
        scheduleEditorSaveState = .idle
        isShowingScheduleWarning = false
        checkIns = []
        partnerContact = nil
        audioExportURL = nil
        activeStructuredExportToken = nil
        activeStructuredExportTask?.cancel()
        activeStructuredExportTask = nil
        exportURL = nil
        if !usesInstallation {
            audioController.stopPlayback()
        }
        playbackState = .idle
        accountAccessState = .signedOut
        resetNavigation()
    }

    private func deletionFeedback(for error: Error) -> String {
        if let error = error as? AuthenticationError {
            switch error {
            case .wrongAccount:
                return "The provider account did not match this protected account. Local data was kept."
            case .cancelled:
                return "Provider reauthentication was cancelled. Local data was kept."
            default:
                break
            }
        }
        if let error = error as? DeletionError {
            switch error {
            case .wrongAccount:
                return "The provider account did not match this protected account. Local data was kept."
            case .recentReauthenticationRequired:
                return "A fresh Apple or Google sign-in is required before deletion. Local data was kept."
            case .localCleanupFailed:
                return "The account was deleted remotely, but local cleanup did not finish. " +
                    "Retry to complete local cleanup."
            case .remoteDeletionFailedRecoverable:
                return "Account deletion could not finish. Local data was kept. Retry to resume the same request."
            case .remoteDeletionRejected:
                return "The server rejected this deletion request. Local data was kept. Reauthenticate and try again."
            }
        }
        return "Account deletion did not complete. Local data was kept. You can retry the same request."
    }

    static var defaultStructuredExportDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SleepParalysisCompanionStructuredExports", isDirectory: true)
    }

    private func cleanupAllStructuredExports() async {
        await drainAndFenceStructuredExports()
        try? await store.removeAllStructuredExports(in: structuredExportDirectory)
    }

    // MARK: - Subscriptions & Access Gating

    private static func onboardingPaywallKey(for profileID: UUID) -> String {
        "spc.onboardingPaywallPresented.\(profileID.uuidString)"
    }

    private func hasShownOnboardingPaywall(for profileID: UUID) -> Bool {
        if usesInstallation {
            guard let generation = installationGeneration else { return false }
            return installation?.effects(for: self)?.preferences(
                .hasShownOnboardingPaywall,
                generation: generation
            ) ?? false
        }
        return defaults.bool(forKey: Self.onboardingPaywallKey(for: profileID))
    }

    private func markOnboardingPaywallShown(for profileID: UUID) {
        if usesInstallation {
            guard let generation = installationGeneration else { return }
            _ = installation?.effects(for: self)?.preferences(
                .markOnboardingPaywallShown,
                generation: generation
            )
            return
        }
        defaults.set(true, forKey: Self.onboardingPaywallKey(for: profileID))
    }

    private func clearOnboardingPaywallShown(for profileID: UUID) {
        if usesInstallation {
            guard let generation = installationGeneration else { return }
            _ = installation?.effects(for: self)?.preferences(
                .clearOnboardingPaywallShown,
                generation: generation
            )
            return
        }
        defaults.removeObject(forKey: Self.onboardingPaywallKey(for: profileID))
    }

    private var isSubscriptionPublicationActive: Bool {
        guard permitsPresentation else { return false }
        return !usesInstallation || (launchDestination != .loading && launchDestination != .authentication)
    }

    func presentPaywall(source: String = "manual") {
        guard permitsPresentation else { return }
        if usesInstallation, launchDestination != .home {
            return
        }
        guard !isPaywallPresented else { return }
        purchaseErrorMessage = nil
        purchasePendingMessage = nil
        paywallSessionID = UUID()
        paywallSource = source
        isPaywallPresented = true
        trackPaywallImpression(source: source)
    }

    private func trackPaywallImpression(source: String) {
        trackAnalytics(.paywallViewed, parameters: ["source": source])
    }

    private func resumeOnboardingPlan(_ plan: PendingOnboardingPlan) {
        pendingOnboardingPlan = plan
        resetNavigation()
        selectedTab = .home
        if subscriptionEntitlement.isActive {
            completeOnboardingPlan()
        } else {
            launchDestination = .chooseYourPlan
        }
    }

    /// An active presentation is an impression, not a completed checkout. If
    /// interrupted here, return to this step until Skip or verified access.
    func onboardingPlanAppeared() {
        guard permitsPresentation, launchDestination == .chooseYourPlan, let profileID,
              !subscriptionEntitlement.isActive, !hasShownOnboardingPaywall(for: profileID)
        else { return }
        markOnboardingPaywallShown(for: profileID)
        trackPaywallImpression(source: "onboarding")
    }

    func skipOnboardingPlan() {
        guard permitsPresentation, launchDestination == .chooseYourPlan else { return }
        purchaseErrorMessage = nil
        purchasePendingMessage = nil
        completeOnboardingPlan()
    }

    private func finishOnboardingPlanIfPresented() {
        guard permitsPresentation, launchDestination == .chooseYourPlan else { return }
        completeOnboardingPlan()
    }

    private func completeOnboardingPlan() {
        guard !isCompletingPlan else { return }
        guard pendingOnboardingPlan != .none, let userID, let profileID else {
            enterHomeAfterPlan()
            return
        }
        let plan = pendingOnboardingPlan
        isCompletingPlan = true
        Task { @MainActor [weak self, store] in
            do {
                try await store.completeOnboardingPlan(profileID: profileID, userID: userID)
            } catch {
                guard let self, self.permitsPresentation,
                      self.profileID == profileID, self.userID == userID else { return }
                self.isCompletingPlan = false
                self.launchDestination = .chooseYourPlan
                self.feedbackMessage = "We couldn’t save your setup. Tap Skip to try again."
                return
            }
            guard let self, self.permitsPresentation,
                  self.profileID == profileID, self.userID == userID else { return }
            self.isCompletingPlan = false
            self.pendingOnboardingPlan = .none
            self.enterHomeAfterPlan()
            // System permission dialogs must never cover checkout.
            await self.refreshScheduleDeviceArtifacts(
                requestPermission: plan == .showThenRequestReminders,
                userID: userID,
                profileID: profileID
            )
        }
    }

    private func enterHomeAfterPlan() {
        launchDestination = .home
        resetNavigation()
        selectedTab = .home
        surfaceDeferredScheduleWarningsIfNeeded()
    }

    private func surfaceDeferredScheduleWarningsIfNeeded() {
        guard launchDestination == .home, hasOutstandingScheduleWarning else { return }
        feedbackMessage = composedScheduleWarningMessage()
        isShowingScheduleWarning = true
    }

    func dismissPaywall() {
        guard isPaywallPresented else { return }
        isPaywallPresented = false
        paywallSessionID = nil
        purchaseErrorMessage = nil
        purchasePendingMessage = nil
    }

    func refreshSubscriptionStatus() async {
        guard isSubscriptionPublicationActive else { return }
        let token = subscriptionPublicationToken
        let status = await subscriptionService.refreshEntitlements()
        guard !Task.isCancelled, matchesSubscriptionPublication(token) else { return }
        applySubscriptionEntitlement(status)
    }

    private func applySubscriptionEntitlement(_ status: SubscriptionEntitlementStatus) {
        guard isSubscriptionPublicationActive else { return }
        let previous = subscriptionEntitlement
        subscriptionEntitlement = status
        if status.isActive {
            if status.activeTier != previous.activeTier {
                purchasePendingMessage = nil
                purchaseErrorMessage = nil
            }
            finishOnboardingPlanIfPresented()
        }
    }

    func resolveSubscriptionGroupID() async -> String? {
        guard !usesInstallation || permitsPresentation else { return nil }
        let token = subscriptionPublicationToken
        if let subscriptionGroupID, !subscriptionGroupID.isEmpty {
            return subscriptionGroupID
        }
        if let existing = await subscriptionService.subscriptionGroupID, !existing.isEmpty {
            guard matchesSubscriptionPublication(token) else { return nil }
            subscriptionGroupID = existing
            return existing
        }
        do {
            let products = try await subscriptionService.loadProducts()
            guard matchesSubscriptionPublication(token) else { return nil }
            let tiers = products.compactMap { SubscriptionProductTier(productID: $0.id) }
            if !tiers.isEmpty {
                availableProducts = tiers
            }
            if let loadedGroupID = await subscriptionService.subscriptionGroupID, !loadedGroupID.isEmpty {
                guard matchesSubscriptionPublication(token) else { return nil }
                subscriptionGroupID = loadedGroupID
                return loadedGroupID
            }
        } catch {
            return nil
        }
        return nil
    }

    private func userFacingErrorMessage(for error: SubscriptionError) -> String {
        switch error {
        case .accountOwnershipConflict, .unlinkedPurchase, .signInRequired:
            return error.localizedDescription
        case .productNotFound:
            return "The selected subscription option is currently unavailable. Please try again later."
        case .unverifiedTransaction:
            return "We could not verify this transaction with the App Store. Please try again."
        case .purchaseFailed:
            return "The purchase could not be completed. Please try again."
        case let .restoreFailed(message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.contains("0x") || trimmed.contains("eyJ") || trimmed.contains("Token") {
                return "We were unable to restore your purchases. Please try again later."
            }
            return trimmed
        case .networkError:
            return "A connection error occurred. Please check your internet connection and try again."
        case .userCancelled:
            return "The purchase was cancelled."
        case .unknown:
            return "An unexpected error occurred. Please try again."
        }
    }

    func purchase(tier: SubscriptionProductTier) async {
        await performPurchase(tier: tier, reviewedProduct: nil, requiresOnboarding: false)
    }

    func purchaseOnboarding(tier: SubscriptionProductTier, reviewedProduct: ReviewedSubscriptionProduct) async {
        guard launchDestination == .chooseYourPlan,
              !subscriptionEntitlement.isActive,
              reviewedProduct.tier == tier,
              reviewedProduct.productID == tier.productID
        else {
            return
        }
        await performPurchase(tier: tier, reviewedProduct: reviewedProduct, requiresOnboarding: true)
    }

    func purchaseCheckout(
        tier: SubscriptionProductTier,
        reviewedProduct: ReviewedSubscriptionProduct,
        sessionID: UUID
    ) async {
        guard isPaywallPresented,
              paywallSessionID == sessionID,
              reviewedProduct.tier == tier,
              reviewedProduct.productID == tier.productID,
              !subscriptionEntitlement.hasLifetimeAccess,
              !(subscriptionEntitlement.isActive && subscriptionEntitlement.activeTier == tier)
        else { return }
        await performPurchase(
            tier: tier,
            reviewedProduct: reviewedProduct,
            requiresOnboarding: false,
            requiredPaywallSessionID: sessionID
        )
    }

    private func canStartPurchase(
        tier: SubscriptionProductTier,
        reviewedProduct: ReviewedSubscriptionProduct?,
        requiresOnboarding: Bool,
        requiredPaywallSessionID: UUID?
    ) -> Bool {
        guard isSubscriptionPublicationActive, !isPurchasing, !isRestoring,
              !subscriptionEntitlement.hasLifetimeAccess
        else { return false }
        let validProduct = reviewedProduct.map { $0.tier == tier && $0.productID == tier.productID } ?? true
        let validOnboarding = !requiresOnboarding ||
            (launchDestination == .chooseYourPlan && !subscriptionEntitlement.isActive)
        let validPaywall = requiredPaywallSessionID == nil || (
            isPaywallPresented
                && paywallSessionID == requiredPaywallSessionID
                && !(subscriptionEntitlement.isActive && subscriptionEntitlement.activeTier == tier)
        )
        return validProduct && validOnboarding && validPaywall
    }

    private func performPurchase(
        tier: SubscriptionProductTier,
        reviewedProduct: ReviewedSubscriptionProduct?,
        requiresOnboarding: Bool,
        requiredPaywallSessionID: UUID? = nil
    ) async {
        guard canStartPurchase(
            tier: tier,
            reviewedProduct: reviewedProduct,
            requiresOnboarding: requiresOnboarding,
            requiredPaywallSessionID: requiredPaywallSessionID
        ) else { return }
        let publicationToken = subscriptionPublicationToken
        isPurchasing = true
        purchaseErrorMessage = nil
        purchasePendingMessage = nil
        let isOnboardingPlan = launchDestination == .chooseYourPlan
        let checkoutSession = paywallSessionID
        let checkoutIsCurrent = {
            self.matchesSubscriptionPublication(publicationToken)
                && self.paywallSessionID == checkoutSession
                && (isOnboardingPlan || self.launchDestination != .chooseYourPlan)
        }
        let showFeedback = { (message: String, isPending: Bool) in
            self.setPurchaseFeedback(message, isPending: isPending, checkoutIsCurrent: checkoutIsCurrent())
        }
        let analyticsSource = isOnboardingPlan ? "onboarding" : (requiredPaywallSessionID == nil ? nil : paywallSource)
        let purchaseParameters = purchaseAnalyticsParameters(tier: tier, source: analyticsSource)
        trackAnalytics(.purchaseStarted, parameters: purchaseParameters)
        defer {
            if matchesSubscriptionPublication(publicationToken) {
                isPurchasing = false
            }
        }

        do {
            let outcome = try await submitPurchase(tier: tier, reviewedProduct: reviewedProduct)
            guard matchesSubscriptionPublication(publicationToken) else { return }
            await handlePurchaseOutcome(
                outcome,
                publicationToken: publicationToken,
                purchaseParameters: purchaseParameters,
                checkoutIsCurrent: checkoutIsCurrent,
                showFeedback: showFeedback
            )
        } catch let error as SubscriptionError {
            guard matchesSubscriptionPublication(publicationToken) else { return }
            showFeedback(userFacingErrorMessage(for: error), false)
            trackAnalytics(
                .purchaseFailed,
                parameters: purchaseParameters.merging(["reason": error.analyticsReason]) { _, new in new }
            )
        } catch {
            guard matchesSubscriptionPublication(publicationToken) else { return }
            showFeedback("The purchase could not be completed. Please try again.", false)
            trackAnalytics(
                .purchaseFailed,
                parameters: purchaseParameters.merging(["reason": "unknown"]) { _, new in new }
            )
        }
    }

    private func handlePurchaseOutcome(
        _ outcome: PurchaseOutcome,
        publicationToken: SubscriptionPublicationToken,
        purchaseParameters: [String: String],
        checkoutIsCurrent: () -> Bool,
        showFeedback: (String, Bool) -> Void
    ) async {
        if outcome.isSuccess {
            await refreshSubscriptionStatus()
            guard matchesSubscriptionPublication(publicationToken) else { return }
            if subscriptionEntitlement.isActive {
                if checkoutIsCurrent() {
                    dismissPaywall()
                }
                trackAnalytics(.purchaseSucceeded, parameters: purchaseParameters)
            } else {
                showFeedback("We couldn't confirm Premium access yet. Try restoring your purchases.", false)
                trackAnalytics(
                    .purchaseFailed,
                    parameters: purchaseParameters.merging(["reason": "entitlement_unavailable"]) { _, new in new }
                )
            }
            return
        }
        switch outcome {
        case .pending:
            showFeedback(
                "Your purchase is pending approval. Premium access will unlock automatically once approved.",
                true
            )
        case let .failed(error):
            showFeedback(userFacingErrorMessage(for: error), false)
            trackAnalytics(
                .purchaseFailed,
                parameters: purchaseParameters.merging(["reason": error.analyticsReason]) { _, new in new }
            )
        case .userCancelled, .success, .mockSuccess:
            break
        }
    }

    private func setPurchaseFeedback(_ message: String, isPending: Bool, checkoutIsCurrent: Bool) {
        guard checkoutIsCurrent else { return }
        if isPending {
            guard !subscriptionEntitlement.hasLifetimeAccess else { return }
            purchaseErrorMessage = nil
            purchasePendingMessage = message
        } else {
            purchaseErrorMessage = message
        }
    }

    private func submitPurchase(
        tier: SubscriptionProductTier,
        reviewedProduct: ReviewedSubscriptionProduct?
    ) async throws -> PurchaseOutcome {
        if let reviewedProduct {
            return try await subscriptionService.purchase(reviewedProduct)
        }
        return try await subscriptionService.purchase(tier: tier)
    }

    private func purchaseAnalyticsParameters(tier: SubscriptionProductTier, source: String?) -> [String: String] {
        var parameters = ["tier": tier.rawValue]
        if let source {
            parameters["source"] = source
        }
        return parameters
    }

    func restorePurchases() async {
        guard isSubscriptionPublicationActive, !isPurchasing, !isRestoring else { return }
        let publicationToken = subscriptionPublicationToken
        isRestoring = true
        purchaseErrorMessage = nil
        purchasePendingMessage = nil
        let wasPaywallPresented = isPaywallPresented
        let checkoutSessionID = paywallSessionID
        let isOnboardingPlanPresented = launchDestination == .chooseYourPlan
        let wasCheckoutPresented = wasPaywallPresented || isOnboardingPlanPresented
        let source = isOnboardingPlanPresented ? "onboarding" : (wasPaywallPresented ? "paywall" : "settings")
        trackAnalytics(.restoreTapped, parameters: ["source": source])
        defer {
            if matchesSubscriptionPublication(publicationToken) {
                isRestoring = false
            }
        }

        do {
            let status = try await subscriptionService.restorePurchases()
            guard matchesSubscriptionPublication(publicationToken) else { return }
            applySubscriptionEntitlement(status)
            handleRestoredEntitlement(
                status,
                wasPaywallPresented: wasPaywallPresented,
                checkoutSessionID: checkoutSessionID,
                isOnboardingPlanPresented: isOnboardingPlanPresented,
                wasCheckoutPresented: wasCheckoutPresented
            )
        } catch let error as SubscriptionError {
            guard matchesSubscriptionPublication(publicationToken) else { return }
            presentRestoreFeedback(
                userFacingErrorMessage(for: error),
                wasCheckoutPresented: wasCheckoutPresented,
                wasPaywallPresented: wasPaywallPresented,
                sessionID: checkoutSessionID,
                wasOnboardingPresented: isOnboardingPlanPresented
            )
        } catch {
            guard matchesSubscriptionPublication(publicationToken) else { return }
            presentRestoreFeedback(
                "We were unable to restore your purchases. Please try again later.",
                wasCheckoutPresented: wasCheckoutPresented,
                wasPaywallPresented: wasPaywallPresented,
                sessionID: checkoutSessionID,
                wasOnboardingPresented: isOnboardingPlanPresented
            )
        }
    }

    private func handleRestoredEntitlement(
        _ status: SubscriptionEntitlementStatus,
        wasPaywallPresented: Bool,
        checkoutSessionID: UUID?,
        isOnboardingPlanPresented: Bool,
        wasCheckoutPresented: Bool
    ) {
        guard status.isActive else {
            presentRestoreFeedback(
                "No active subscription found to restore.",
                wasCheckoutPresented: wasCheckoutPresented,
                wasPaywallPresented: wasPaywallPresented,
                sessionID: checkoutSessionID,
                wasOnboardingPresented: isOnboardingPlanPresented
            )
            return
        }
        let checkoutIsCurrent = isRestoreContextCurrent(
            wasPaywallPresented: wasPaywallPresented,
            sessionID: checkoutSessionID,
            wasOnboardingPresented: isOnboardingPlanPresented
        )
        if wasPaywallPresented, checkoutIsCurrent {
            dismissPaywall()
        }
        if checkoutIsCurrent {
            purchaseErrorMessage = nil
            purchasePendingMessage = nil
            finishOnboardingPlanIfPresented()
        }
        if !wasPaywallPresented, !isOnboardingPlanPresented {
            feedbackMessage = "Your purchases were restored."
        }
    }

    private func isRestoreContextCurrent(
        wasPaywallPresented: Bool,
        sessionID: UUID?,
        wasOnboardingPresented: Bool
    ) -> Bool {
        if wasPaywallPresented {
            return isPaywallPresented && paywallSessionID == sessionID
        }
        return wasOnboardingPresented && launchDestination == .chooseYourPlan
    }

    private func presentRestoreFeedback(
        _ message: String,
        wasCheckoutPresented: Bool,
        wasPaywallPresented: Bool,
        sessionID: UUID?,
        wasOnboardingPresented: Bool
    ) {
        let isCurrent = isRestoreContextCurrent(
            wasPaywallPresented: wasPaywallPresented,
            sessionID: sessionID,
            wasOnboardingPresented: wasOnboardingPresented
        )
        if wasCheckoutPresented, isCurrent {
            purchaseErrorMessage = message
        } else if !wasCheckoutPresented {
            feedbackMessage = message
        }
    }

    func accessDecision(
        for capability: ProductCapability,
        platform: PlatformCapabilities = .all,
        release: ReleaseGates = .all,
        external: ExternalAvailability = .all
    ) -> AccessDecision {
        accessPolicy.decision(
            for: capability,
            platform: platform,
            release: release,
            premium: subscriptionEntitlement.premiumAccess,
            external: external
        )
    }

    func checkAccess(
        for capability: ProductCapability,
        platform: PlatformCapabilities = .all,
        release: ReleaseGates = .all,
        external: ExternalAvailability = .all
    ) -> Bool {
        accessDecision(
            for: capability,
            platform: platform,
            release: release,
            external: external
        ) == .allowed
    }

    func checkAccess(for utility: AppUtility) -> Bool {
        accessPolicy.decision(
            for: utility,
            premium: subscriptionEntitlement.premiumAccess
        ) == .allowed
    }

    func executeGated(
        capability: ProductCapability,
        platform: PlatformCapabilities = .all,
        release: ReleaseGates = .all,
        external: ExternalAvailability = .all,
        action: () -> Void
    ) {
        switch accessDecision(
            for: capability,
            platform: platform,
            release: release,
            external: external
        ) {
        case .allowed:
            action()
        case .premiumRequired:
            presentPaywall(source: "gate_\(capability.analyticsName)")
        case .unavailable:
            feedbackMessage = "This feature is currently unavailable."
        }
    }
}

private extension ProductCapability {
    var analyticsName: String {
        switch self {
        case .curatedAudio:
            "curated_audio"
        case .personalAudio:
            "personal_audio"
        case .checkInHistory:
            "checkin_history"
        }
    }
}

private extension SubscriptionError {
    var analyticsReason: String {
        switch self {
        case .accountOwnershipConflict, .unlinkedPurchase, .signInRequired:
            "account_unavailable"
        case .productNotFound:
            "product_not_found"
        case .unverifiedTransaction:
            "unverified_transaction"
        case .purchaseFailed:
            "purchase_failed"
        case .restoreFailed:
            "restore_failed"
        case .networkError:
            "network_error"
        case .userCancelled:
            "user_cancelled"
        case .unknown:
            "unknown"
        }
    }
}

private actor AppAccountLocalDataRemover: LocalAccountDataRemoving {
    private let store: IntegratedPhase1Store
    private let reminders: SleepReminderService
    private let audioFiles: PersonalAudioFileStore
    private let structuredExportDirectory: URL
    private let profileID: UUID
    private let userID: UUID

    init(
        store: IntegratedPhase1Store,
        reminders: SleepReminderService,
        audioFiles: PersonalAudioFileStore,
        structuredExportDirectory: URL,
        profileID: UUID,
        userID: UUID
    ) {
        self.store = store
        self.reminders = reminders
        self.audioFiles = audioFiles
        self.structuredExportDirectory = structuredExportDirectory
        self.profileID = profileID
        self.userID = userID
    }

    func deleteAllLocalData() async throws {
        do {
            try await reminders.removeAllAppCreatedAlarms()
            try await audioFiles.deleteAll(profileID: profileID)
            try await store.removeAllStructuredExports(in: structuredExportDirectory)
            try await store.deleteAllLocalData(userID: userID)
        } catch {
            throw DeletionError.localCleanupFailed
        }
    }
}
