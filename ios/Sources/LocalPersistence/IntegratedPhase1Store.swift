import Foundation

nonisolated struct Phase1ResumeSnapshot: Sendable {
    let profile: LocalProfile
    let questionnaireDraft: QuestionnaireDraft?
    let persona: PersonaAnswerAggregate?
    let clips: [PersonalAudioClipMetadata]
    let audioDefault: LocalRecoveryAudioDefault?
    let schedule: SleepSchedule
    let schedules: [AlarmSchedule]
    let checkIns: [SubmittedCheckIn]
    let settings: AppSettings
    let partnerContact: PartnerContact?
}

enum AlarmScheduleSavePhase: Sendable {
    case beforeSQLiteWrite
    case afterSQLiteCommitBeforeQueue
}

enum AlarmScheduleSaveError: Error {
    case postCommitSyncQueueFailed(committed: AlarmSchedule, underlying: Error)
}

actor IntegratedPhase1Store {
    private let location: LocalStoreLocation
    private let protection: any ProtectedFileApplying
    private let preferences: AccountBoundPreferencesStore
    private let remote: (any RemoteMutationGateway)?
    private let alarmSaveHook: (@Sendable (AlarmScheduleSavePhase, AlarmSchedule) async throws -> Void)?
    private var database: LocalDatabase?
    private var pendingSyncTask: Task<Void, Never>?
    private var needsAdditionalSyncPass = false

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

    func resume(session: AuthenticationSessionMaterial) async throws -> Phase1ResumeSnapshot {
        let database = try databaseInstance()
        let profile = try await database.activateAuthenticatedProfile(
            userID: session.userID,
            provider: session.provider,
            sessionExpiresAt: session.expiresAt,
            now: Date()
        )
        try await enqueueInitialRemoteState(database: database, profile: profile)
        if remote != nil {
            // Recovery is transactional and optional. A busy worker or a failed write
            // leaves the original queue intact for the next launch.
            try? await database.prepareLegacySettingsRecovery(profileID: profile.id, owner: session.userID)
        }
        let snapshot = try await snapshot(profile: profile, userID: session.userID)
        launchBackgroundSync(profileID: profile.id, userID: session.userID)
        return snapshot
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
            files: CatalogAudioFileStore(),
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
        userID: UUID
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
            completedAt: now
        )
        await synchronizePending(profileID: profileID, userID: userID)
        return preference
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
        Task { [weak self] in
            await self?.synchronizePending(profileID: value.profileID, userID: userID)
        }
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
        let snapshot = try await databaseInstance().exportSnapshot(
            appVersion: appVersion,
            policyVersions: ["persona_routing": PersonaRouting.initialRuleVersion],
            profileID: profileID,
            authenticatedUserID: userID,
            scope: .lastSyncedLocalSnapshot
        )
        let service = LocalExportService(
            clock: SystemPhase1BClock(),
            identifier: SystemIdentifierGenerator(),
            protection: SystemProtectedFileApplicator()
        )
        let artifact = try service.create(snapshot: snapshot, profileID: profileID, in: directory)
        try await databaseInstance().saveExportMetadata(artifact.metadata)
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

    func deleteAllLocalData(userID: UUID) async throws {
        try await preferences.delete(userID: userID)
        try await databaseInstance().deleteAllLocalData()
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
        return Phase1ResumeSnapshot(
            profile: profile,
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

    private func launchBackgroundSync(profileID: UUID, userID: UUID) {
        if pendingSyncTask != nil {
            needsAdditionalSyncPass = true
            return
        }
        pendingSyncTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                await self.clearAdditionalSyncPassFlag()
                await self.synchronizePending(profileID: profileID, userID: userID)
            } while await self.consumeAdditionalSyncPassFlag()
            await self.clearPendingSyncTask()
        }
    }

    private func clearAdditionalSyncPassFlag() {
        needsAdditionalSyncPass = false
    }

    private func consumeAdditionalSyncPassFlag() -> Bool {
        let value = needsAdditionalSyncPass
        needsAdditionalSyncPass = false
        return value
    }

    private func clearPendingSyncTask() {
        pendingSyncTask = nil
    }

    private func synchronizePending(profileID: UUID, userID: UUID) async {
        guard let remote, let database = try? databaseInstance() else { return }
        let engine = SynchronizationEngine(
            database: database,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: database),
            remote: remote,
            clock: SystemPhase1BClock(),
            random: SystemUnitIntervalRandom()
        )
        for _ in 0 ..< 50 {
            guard await (try? engine.synchronizeNext(
                profileID: profileID,
                authenticatedUserID: userID
            )) == true else {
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
            protection: SystemProtectedFileApplicator()
        )
    }
}

actor AccountBoundPreferencesStore {
    private let keychain: any KeychainClient
    private let service = "app.sleepcompanion.spc.phase1.preferences"

    init(keychain: any KeychainClient = SystemKeychainClient()) {
        self.keychain = keychain
    }

    func read(userID: UUID) throws -> SleepSchedule? {
        guard let data = try keychain.read(service: service, account: userID.uuidString) else {
            return nil
        }
        return try JSONDecoder().decode(SleepSchedule.self, from: data)
    }

    func write(_ schedule: SleepSchedule, userID: UUID) throws {
        try keychain.write(
            JSONEncoder().encode(schedule),
            service: service,
            account: userID.uuidString
        )
    }

    func delete(userID: UUID) throws {
        try keychain.delete(service: service, account: userID.uuidString)
    }
}
