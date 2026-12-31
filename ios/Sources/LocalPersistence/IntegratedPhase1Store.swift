import Foundation

enum AlarmScheduleSavePhase: Sendable {
    case beforeSQLiteWrite
    case afterSQLiteCommitBeforeQueue
}

/// Test-only resume hooks after identity write and before snapshot/background sync.
enum Phase1ResumeStage: String, Sendable {
    case willActivate
    case willSnapshot
}

enum AlarmScheduleSaveError: Error {
    case postCommitSyncQueueFailed(committed: AlarmSchedule, underlying: Error)
}

actor IntegratedPhase1Store {
    nonisolated let location: LocalStoreLocation
    private let protection: any ProtectedFileApplying
    private let preferences: AccountBoundPreferencesStore
    private let remote: (any RemoteMutationGateway)?
    private let alarmSaveHook: (@Sendable (AlarmScheduleSavePhase, AlarmSchedule) async throws -> Void)?
    private var database: LocalDatabase?
    private var pendingSyncTask: Task<Void, Never>?
    private var pendingSyncTarget: (profileID: UUID, userID: UUID)?
    private var pendingSyncGeneration: UInt64?
    private var syncGeneration: UInt64 = 0
    private var needsAdditionalSyncPass = false
    /// AUTH-1C: latest resume attempt registered with this store. A
    /// superseded resume stops before snapshot/worker side effects.
    private var latestResumeAttemptID: UUID?
    private var resumeInterception: (@Sendable (Phase1ResumeStage) async throws -> Void)?
    private var profileLookupInterception: (@Sendable () async throws -> Void)?
    private var exportDirectoryEpoch: UInt64 = 0
    private var exportFileOperations: StructuredExportFileOperations = .live
    private var exportInterception: (@Sendable () async throws -> Void)?

    /// Test-only post-acceptance activation faults (AUTH-1B.2).
    func setResumeInterception(_ hook: (@Sendable (Phase1ResumeStage) async throws -> Void)?) {
        resumeInterception = hook
    }

    /// Test-only interception for read-only profile lookup faults (AUTH-2.2).
    /// Nil in production.
    func setProfileLookupInterception(_ hook: (@Sendable () async throws -> Void)?) {
        profileLookupInterception = hook
    }

    /// Test-only structured export removal faults (AUTH-2.2.1).
    func setExportFileOperations(_ operations: StructuredExportFileOperations) {
        exportFileOperations = operations
    }

    /// Test-only interception between snapshot and ZIP creation (AUTH-2.2.1).
    func setExportInterception(_ hook: (@Sendable () async throws -> Void)?) {
        exportInterception = hook
    }

    init(
        location: LocalStoreLocation,
        protection: any ProtectedFileApplying = SystemProtectedFileApplicator(),
        preferences: AccountBoundPreferencesStore = AccountBoundPreferencesStore(),
        remote: (any RemoteMutationGateway)? = nil,
        alarmSaveHook: (@Sendable (AlarmScheduleSavePhase, AlarmSchedule) async throws -> Void)? = nil
    ) {
        self.location = location
        self.protection = protection
        self.preferences = preferences
        self.remote = remote
        self.alarmSaveHook = alarmSaveHook
    }

    nonisolated func sibling(at destination: LocalStoreLocation) -> IntegratedPhase1Store {
        IntegratedPhase1Store(location: destination, protection: protection, preferences: preferences, remote: remote)
    }

    func linkedOwner() async throws -> UUID? {
        guard let profile = try await databaseInstance().activeProfile() else { return nil }
        guard let owner = profile.accountUserID, profile.ownership == .accountLinked,
              profile.accountLinkState == .linked else { throw AuthenticationError.wrongAccount }
        return owner
    }

    /// AUTH-2 read-only entry hint from the saved local profile binding.
    func savedAccountEntryHint() async throws -> SavedAccountEntryHint {
        try await databaseInstance().savedAccountEntryHint()
    }

    func automaticRestoreProfileID() async throws -> UUID? {
        guard let profile = try await databaseInstance().activeProfile(),
              profile.ownership == .accountLinked, profile.accountLinkState == .linked
        else { return nil }
        guard profile.accountUserID != nil else { throw LocalDatabaseError.corruptOrUnreadable }
        return profile.id
    }

    /// Read-only profile lookup for deletion-cleanup retry (AUTH-2.1):
    /// resolves the profile that still owns local artifacts when the
    /// in-memory session is already closed. Performs no writes.
    func profileID(forAccountUserID userID: UUID) async throws -> UUID? {
        if let profileLookupInterception {
            try await profileLookupInterception()
        }
        return try await databaseInstance().profileID(forAccountUserID: userID)
    }

    /// AUTH-1B local preparation: validates a sign-in candidate against
    /// the protected profile without any durable side effect — no profile
    /// creation, no queue enqueue, no snapshot, and no background sync.
    /// `resume` re-checks the same guard transactionally on acceptance.
    func validateAuthenticatedCandidate(session: AuthenticationSessionMaterial) async throws {
        let database = try databaseInstance()
        if let owner = try await database.firstProfileAccountUserID(), owner != session.userID {
            throw AuthenticationError.wrongAccount
        }
    }

    /// - Parameter credentialRecovery: recover credential-parked
    ///   operations (AUTH-1B.2). True only when the caller holds verified
    ///   matching authentication: interactive sign-in acceptance, or a
    ///   fresh/refreshed restore. False for offline-preserved sessions and
    ///   by default, so rejected candidates can never trigger recovery.
    ///   Runs after the transactional ownership guard, before new work is
    ///   enqueued, so recovered work keeps its queue order. A failed write
    ///   leaves the original queue intact for the next verified launch.
    func resume(
        session: AuthenticationSessionMaterial,
        credentialRecovery: Bool = false,
        attemptID: UUID? = nil,
        restoringProfileID: UUID? = nil
    ) async throws -> Phase1ResumeSnapshot {
        if let attemptID {
            latestResumeAttemptID = attemptID
        }
        let database = try databaseInstance()
        if let resumeInterception {
            try await resumeInterception(.willActivate)
        }
        try checkResumeAttempt(attemptID)
        let profile = try await database.activateAuthenticatedProfile(
            userID: session.userID,
            provider: session.provider,
            sessionExpiresAt: session.expiresAt,
            now: Date(),
            restoringProfileID: restoringProfileID
        )
        if credentialRecovery {
            _ = try? await database.recoverCredentialParkedOperations(
                profileID: profile.id,
                owner: session.userID,
                now: Date()
            )
        }
        try await enqueueInitialRemoteState(database: database, profile: profile)
        if remote != nil {
            // Recovery is transactional and optional. A busy worker or a failed write
            // leaves the original queue intact for the next launch.
            try? await database.prepareLegacySettingsRecovery(profileID: profile.id, owner: session.userID)
        }
        if let resumeInterception {
            try await resumeInterception(.willSnapshot)
        }
        // AUTH-1C: a resume superseded while snapshot preparation was
        // suspended stops here — no snapshot, no background worker, and
        // no publication for the stale attempt.
        try checkResumeAttempt(attemptID)
        let snapshot = try await snapshot(profile: profile, userID: session.userID)
        try checkResumeAttempt(attemptID)
        launchBackgroundSync(profileID: profile.id, userID: session.userID)
        return snapshot
    }

    private func checkResumeAttempt(_ attemptID: UUID?) throws {
        // Cooperative cancellation (logout, superseding activation, newer
        // failed/cancelled provider attempt) must stop a parked resume even
        // when no newer store attempt has registered. Providers and gates
        // may ignore task cancellation, so every post-suspension boundary
        // checks both ownership and cancellation.
        if Task.isCancelled {
            throw CancellationError()
        }
        guard let attemptID, let latestResumeAttemptID, latestResumeAttemptID != attemptID else {
            return
        }
        throw CancellationError()
    }

    func saveDraft(_ draft: QuestionnaireDraft) async throws {
        try await databaseInstance().saveQuestionnaireDraft(draft)
    }

    func completeQuestionnaire(
        profileID: UUID,
        userID: UUID
    ) async throws -> PersonaAnswerAggregate {
        let aggregate = try await databaseInstance().completeQuestionnaireDraft(
            profileID: profileID,
            authenticatedUserID: userID,
            calculatedAt: Date()
        )
        await synchronizePending(profileID: profileID, userID: userID)
        return aggregate
    }

    func replacePersona(_ aggregate: PersonaAnswerAggregate) async throws {
        try await databaseInstance().replacePersonaAnswerAggregate(aggregate)
        await synchronizePending(profileID: aggregate.profileID, userID: aggregate.accountUserID)
    }

    func saveClip(_ metadata: PersonalAudioClipMetadata, userID: UUID) async throws {
        try await databaseInstance().savePersonalAudioClipMetadata(
            metadata,
            authenticatedUserID: userID
        )
    }

    func deleteClip(
        id: UUID,
        profileID: UUID,
        userID: UUID
    ) async throws {
        try await databaseInstance().deletePersonalAudioClipMetadata(
            id: id,
            profileID: profileID,
            authenticatedUserID: userID
        )
    }

    func setAudioDefault(
        _ value: LocalRecoveryAudioDefault,
        profileID: UUID,
        userID: UUID
    ) async throws {
        try await databaseInstance().setLocalRecoveryAudioDefault(
            value,
            profileID: profileID,
            authenticatedUserID: userID,
            updatedAt: Date()
        )
    }

    func makeCatalogAudioService(
        configuration: CatalogAudioRemoteConfiguration
    ) throws -> CatalogAudioService {
        let database = try databaseInstance()
        let remote = try configuration.makeRemoteProvider()
        let cache = CatalogAudioCacheCoordinator(
            remote: remote,
            index: LocalDatabaseCatalogAudioCacheIndex(database: database),
            files: CatalogAudioFileStore(accountFolder: location.accountFolder),
            transfer: configuration.makeTransfer(),
            capacity: SystemCatalogAudioStorageCapacityChecker()
        )
        return CatalogAudioService(
            remote: remote,
            catalogIndex: LocalDatabaseCatalogAudioMetadataIndex(database: database),
            cache: cache
        )
    }

    func saveSchedule(
        _ schedule: SleepSchedule,
        profileID: UUID,
        userID: UUID,
        pendingPlan: PendingOnboardingPlan = .none
    ) async throws -> AlarmPreference {
        guard schedule.isValid else { throw Phase1ActionError.invalidSchedule }
        try await preferences.write(schedule, userID: userID)
        let database = try databaseInstance()
        let existing = try await database.alarms(profileID: profileID).first
        let now = Date()
        let alarmID = existing?.id ?? UUID()
        _ = try await database.saveAlarmSchedule(
            AlarmSchedule(
                legacy: schedule,
                id: alarmID,
                profileID: profileID,
                createdAt: existing?.createdAt ?? now,
                updatedAt: now
            ),
            profileID: profileID
        )
        let preference = AlarmPreference(
            id: alarmID,
            profileID: profileID,
            systemAlarmID: nil,
            alarmSoundFileName: AlarmSoundSelectionStore.selectedAlarmSoundFileName(),
            localHour: schedule.wakeHour,
            localMinute: schedule.wakeMinute,
            weekdaysMask: schedule.weekdaysMask,
            snoozeMinutes: nil,
            enabledIntent: schedule.isEnabled,
            systemState: .notScheduled,
            lastScheduleResult: .none,
            createdAt: existing?.createdAt ?? now,
            updatedAt: now,
            revision: (existing?.revision ?? 0) + 1
        )
        try await database.saveAlarm(preference)
        try await preferences.delete(userID: userID)
        try await enqueueLatestUpsert(
            database: database,
            profileID: profileID,
            entityType: .alarm,
            entityID: alarmID,
            revision: (existing?.revision ?? 0) + 1
        )
        try await database.markIntegratedOnboardingComplete(
            profileID: profileID,
            userID: userID,
            completedAt: now,
            pendingPlan: pendingPlan
        )
        // Display the next screen as soon as the local save commits, even offline.
        launchBackgroundSync(profileID: profileID, userID: userID)
        return preference
    }

    func completeOnboardingPlan(profileID: UUID, userID: UUID) async throws {
        try await databaseInstance().completeOnboardingPlan(profileID: profileID, userID: userID)
    }

    func saveAlarmSchedule(
        _ schedule: AlarmSchedule,
        profileID: UUID,
        userID: UUID
    ) async throws -> AlarmSchedule {
        guard schedule.profileID == nil || schedule.profileID == profileID,
              schedule.isValid
        else {
            throw Phase1ActionError.invalidSchedule
        }
        try await alarmSaveHook?(.beforeSQLiteWrite, schedule)
        try Task.checkCancellation()
        let database = try databaseInstance()
        let stored = try await database.saveAlarmSchedule(schedule, profileID: profileID)
        do {
            try await alarmSaveHook?(.afterSQLiteCommitBeforeQueue, stored)
            try await preferences.delete(userID: userID)
            try await enqueueLatestUpsert(
                database: database,
                profileID: profileID,
                entityType: .alarm,
                entityID: stored.id,
                revision: stored.revision
            )
            try await database.markIntegratedOnboardingComplete(
                profileID: profileID,
                userID: userID,
                completedAt: stored.updatedAt
            )
        } catch {
            throw AlarmScheduleSaveError.postCommitSyncQueueFailed(
                committed: stored,
                underlying: error
            )
        }
        launchBackgroundSync(profileID: profileID, userID: userID)
        return stored
    }

    func alarmSchedules(profileID: UUID) async throws -> [AlarmSchedule] {
        try await databaseInstance().alarmSchedules(profileID: profileID)
    }

    func deleteAlarmSchedule(
        id: UUID,
        profileID: UUID,
        userID: UUID
    ) async throws {
        try await databaseInstance().deleteAlarmSchedule(id: id, profileID: profileID)
        try await preferences.delete(userID: userID)
        await synchronizePending(profileID: profileID, userID: userID)
    }

    func alarmPreference(profileID: UUID) async throws -> AlarmPreference? {
        try await databaseInstance().alarms(profileID: profileID).first
    }

    func saveWakeAlarmPreference(
        _ preference: AlarmPreference,
        profileID: UUID,
        userID: UUID
    ) async throws {
        guard preference.profileID == profileID else { throw Phase1ActionError.accountMismatch }
        let database = try databaseInstance()
        try await database.saveAlarm(preference)
        try await enqueueLatestUpsert(
            database: database,
            profileID: profileID,
            entityType: .alarm,
            entityID: preference.id,
            revision: preference.revision
        )
        await synchronizePending(profileID: profileID, userID: userID)
    }

    func saveCheckIn(_ value: SubmittedCheckIn, userID: UUID) async throws {
        let database = try databaseInstance()
        try await database.submitCheckIn(value, draftID: nil)
        try await enqueueLatestUpsert(
            database: database,
            profileID: value.profileID,
            entityType: .checkIn,
            entityID: value.id,
            revision: value.revision
        )
        launchBackgroundSync(profileID: value.profileID, userID: userID)
    }

    func saveProfile(_ profile: LocalProfile, userID: UUID) async throws {
        guard profile.accountUserID == userID else { throw AuthenticationError.wrongAccount }
        let database = try databaseInstance()
        try await database.saveProfile(profile)
        try await enqueueLatestUpsert(
            database: database,
            profileID: profile.id,
            entityType: .profile,
            entityID: profile.id,
            revision: profile.revision
        )
        await synchronizePending(profileID: profile.id, userID: userID)
    }

    func updateDisplayName(
        _ displayName: String,
        profileID: UUID,
        userID: UUID
    ) async throws -> LocalProfile {
        let database = try databaseInstance()
        let updated = try await database.updateProfileDisplayName(
            displayName,
            profileID: profileID,
            userID: userID
        )
        try await enqueueLatestUpsert(
            database: database,
            profileID: updated.id,
            entityType: .profile,
            entityID: updated.id,
            revision: updated.revision
        )
        await synchronizePending(profileID: updated.id, userID: userID)
        return updated
    }

    func saveSettings(_ settings: AppSettings, userID: UUID) async throws {
        let database = try databaseInstance()
        try await database.saveSettings(settings)
        try await enqueueLatestUpsert(
            database: database,
            profileID: settings.profileID,
            entityType: .settings,
            entityID: settings.profileID,
            revision: settings.revision
        )
        await synchronizePending(profileID: settings.profileID, userID: userID)
    }

    func saveLocalSettings(_ settings: AppSettings) async throws {
        try await databaseInstance().saveSettings(settings)
    }

    func updateBedtimeRemindersEnabled(_ enabled: Bool, profileID: UUID) async throws {
        try await databaseInstance().updateBedtimeRemindersEnabled(enabled, profileID: profileID)
    }

    func partnerContact(profileID: UUID) async throws -> PartnerContact? {
        try await databaseInstance().partnerContact(profileID: profileID)
    }

    func savePartnerCallPreferences(_ settings: AppSettings, contact: PartnerContact?, userID: UUID) async throws {
        let operation = makeUpsert(
            profileID: settings.profileID,
            entityType: .settings,
            entityID: settings.profileID,
            revision: settings.revision,
            at: settings.updatedAt
        )
        try await databaseInstance().savePartnerCallPreferences(
            settings,
            contact: contact,
            userID: userID,
            operation: operation
        )
        launchBackgroundSync(profileID: settings.profileID, userID: userID)
    }

    func deleteCheckIn(_ value: SubmittedCheckIn, userID: UUID) async throws {
        try await databaseInstance().deleteCheckIn(
            DeleteCheckInRequest(
                id: value.id,
                profileID: value.profileID,
                date: Date(),
                tombstoneID: UUID(),
                operationID: UUID(),
                idempotencyKey: UUID()
            )
        )
        await synchronizePending(profileID: value.profileID, userID: userID)
    }

    func export(
        profileID: UUID,
        userID: UUID,
        appVersion: String,
        directory: URL
    ) async throws -> ExportArtifact {
        let startEpoch = exportDirectoryEpoch
        try Task.checkCancellation()
        let snapshot = try await databaseInstance().exportSnapshot(
            appVersion: appVersion,
            policyVersions: ["persona_routing": PersonaRouting.initialRuleVersion],
            profileID: profileID,
            authenticatedUserID: userID,
            scope: .lastSyncedLocalSnapshot
        )
        try Task.checkCancellation()
        guard exportDirectoryEpoch == startEpoch else {
            throw CancellationError()
        }
        if let exportInterception {
            try await exportInterception()
        }
        try Task.checkCancellation()
        guard exportDirectoryEpoch == startEpoch else {
            throw CancellationError()
        }
        let service = exportService()
        let artifact = try service.create(snapshot: snapshot, profileID: profileID, in: directory)
        do {
            try await databaseInstance().saveExportMetadata(artifact.metadata)
        } catch {
            try? service.remove(artifact.archiveURL)
            throw error
        }
        guard !Task.isCancelled, exportDirectoryEpoch == startEpoch else {
            try? service.remove(artifact.archiveURL)
            throw CancellationError()
        }
        return artifact
    }

    func cleanupStructuredExports(
        in directory: URL,
        now: Date = Date(),
        maximumEntries: Int = 64
    ) throws {
        try exportService().cleanupExpired(
            in: directory,
            now: now,
            maximumEntries: maximumEntries
        )
    }

    func removeStructuredExport(at url: URL) throws {
        try exportService().remove(url)
    }

    /// Invalidates any overlapping export writers at the store boundary and
    /// removes all app-owned temporary structured exports, propagating errors
    /// (AUTH-2.2.1).
    func removeAllStructuredExports(in directory: URL) throws {
        exportDirectoryEpoch &+= 1
        try exportService().removeAll(in: directory)
    }

    func deleteAllLocalData(userID: UUID) async throws {
        pauseBackgroundSync()
        try await preferences.delete(userID: userID)
        try await databaseInstance().deleteAllLocalData()
    }

    /// Scoped local-data deletion (AUTH-2.2): verifies database ownership
    /// before removing the target profile or its preferences, so a conflicting
    /// replacement profile is never wiped.
    func deleteLocalData(expectedUserID: UUID, expectedProfileID: UUID) async throws {
        pauseBackgroundSync()
        try await databaseInstance().deleteLocalData(
            expectedUserID: expectedUserID,
            expectedProfileID: expectedProfileID
        )
        try await preferences.delete(userID: expectedUserID)
    }

    private func snapshot(
        profile: LocalProfile,
        userID: UUID
    ) async throws -> Phase1ResumeSnapshot {
        let database = try databaseInstance()
        let questionnaireDraft = try await database.questionnaireDraft(
            profileID: profile.id,
            authenticatedUserID: userID
        )
        let persona = try await database.personaAnswerAggregate(
            profileID: profile.id,
            authenticatedUserID: userID
        )
        let clips = try await database.personalAudioClipMetadata(
            profileID: profile.id,
            authenticatedUserID: userID
        )
        let audioDefault = try await database.localRecoveryAudioDefault(
            profileID: profile.id,
            authenticatedUserID: userID
        )
        let legacySchedule = try await preferences.read(userID: userID)
        let schedules = try await database.alarmSchedules(profileID: profile.id)
        let schedule = schedules.first.map(SleepSchedule.init) ?? legacySchedule ?? .defaultValue
        let effectiveSchedules: [AlarmSchedule] = if !schedules.isEmpty {
            schedules
        } else if let legacySchedule {
            [AlarmSchedule(legacy: legacySchedule, profileID: profile.id)]
        } else {
            []
        }
        let checkIns = try await database.checkIns(profileID: profile.id)
        let partnerContact = try await database.partnerContact(profileID: profile.id)
        guard let settings = try await database.settings(profileID: profile.id) else {
            throw LocalDatabaseError.corruptOrUnreadable
        }
        return try await Phase1ResumeSnapshot(
            profile: profile,
            pendingOnboardingPlan: database.pendingOnboardingPlan(profileID: profile.id, userID: userID),
            questionnaireDraft: questionnaireDraft,
            persona: persona,
            clips: clips,
            audioDefault: audioDefault,
            schedule: schedule,
            schedules: effectiveSchedules,
            checkIns: checkIns,
            settings: settings,
            partnerContact: partnerContact
        )
    }

    private func enqueueInitialRemoteState(
        database: LocalDatabase,
        profile: LocalProfile
    ) async throws {
        let now = Date()
        for operation in [
            makeUpsert(
                profileID: profile.id,
                entityType: .profile,
                entityID: profile.id,
                revision: 1,
                at: now
            ),
            makeUpsert(
                profileID: profile.id,
                entityType: .settings,
                entityID: profile.id,
                revision: 1,
                at: now
            ),
        ] {
            try await database.enqueueInitialUpsertIfNeeded(operation)
        }
    }

    private func enqueueLatestUpsert(
        database: LocalDatabase,
        profileID: UUID,
        entityType: SyncEntityType,
        entityID: UUID,
        revision: Int64
    ) async throws {
        try await database.enqueueLatestUpsert(
            makeUpsert(
                profileID: profileID,
                entityType: entityType,
                entityID: entityID,
                revision: revision,
                at: Date()
            )
        )
    }

    private func makeUpsert(
        profileID: UUID,
        entityType: SyncEntityType,
        entityID: UUID,
        revision: Int64,
        at date: Date
    ) -> SynchronizationOperation {
        SynchronizationOperation(
            id: UUID(),
            profileID: profileID,
            entityType: entityType,
            entityID: entityID,
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: max(0, revision - 1),
            localRevision: revision,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: date,
            updatedAt: date
        )
    }

    func pauseBackgroundSync() {
        syncGeneration &+= 1
        needsAdditionalSyncPass = false
        pendingSyncTask?.cancel()
        pendingSyncTask = nil
        pendingSyncTarget = nil
        pendingSyncGeneration = nil
    }

    private func launchBackgroundSync(profileID: UUID, userID: UUID) {
        if pendingSyncTask != nil {
            if pendingSyncTarget?.profileID == profileID, pendingSyncTarget?.userID == userID {
                needsAdditionalSyncPass = true
                return
            }
            pauseBackgroundSync()
        }
        let generation = syncGeneration
        pendingSyncTarget = (profileID: profileID, userID: userID)
        pendingSyncGeneration = generation
        pendingSyncTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                await self.clearAdditionalSyncPassFlag(for: generation)
                await self.synchronizePending(profileID: profileID, userID: userID, expectedGeneration: generation)
            } while await self.consumeAdditionalSyncPassFlag(for: generation)
            await self.clearPendingSyncTask(for: generation)
        }
    }

    private func isSyncGenerationCurrent(_ generation: UInt64) -> Bool {
        syncGeneration == generation
    }

    private func clearAdditionalSyncPassFlag(for generation: UInt64) {
        if syncGeneration == generation {
            needsAdditionalSyncPass = false
        }
    }

    private func consumeAdditionalSyncPassFlag(for generation: UInt64) -> Bool {
        guard syncGeneration == generation, !Task.isCancelled else { return false }
        defer { needsAdditionalSyncPass = false }
        return needsAdditionalSyncPass
    }

    private func clearPendingSyncTask(for generation: UInt64) {
        guard pendingSyncGeneration == generation else { return }
        pendingSyncTask = nil
        pendingSyncTarget = nil
        pendingSyncGeneration = nil
    }

    private func synchronizePending(profileID: UUID, userID: UUID, expectedGeneration: UInt64? = nil) async {
        guard let remote, let database = try? databaseInstance() else { return }
        let generation = expectedGeneration ?? syncGeneration
        let engine = SynchronizationEngine(
            database: database,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: database),
            remote: remote,
            clock: SystemPhase1BClock(),
            random: SystemUnitIntervalRandom(),
            authorizationCheck: { [weak self] in
                guard let self, await self.isSyncGenerationCurrent(generation) else { throw SyncFenceError.staleOwner }
            }
        )
        for _ in 0 ..< 50 {
            guard !Task.isCancelled, syncGeneration == generation else { return }
            guard await (try? engine.synchronizeNext(profileID: profileID, authenticatedUserID: userID)) == true else {
                return
            }
        }
    }

    private func databaseInstance() throws -> LocalDatabase {
        if let database {
            return database
        }
        let url = try location.databaseURL()
        let opened = try LocalDatabase(path: url.path)
        try protection.applyProtection(to: url, kind: .localDatabase)
        database = opened
        return opened
    }

    private func exportService() -> LocalExportService {
        LocalExportService(
            clock: SystemPhase1BClock(),
            identifier: SystemIdentifierGenerator(),
            protection: SystemProtectedFileApplicator(),
            fileOperations: exportFileOperations
        )
    }
}
