import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

final class LocalDatabaseTests: XCTestCase {
    func testB52B3V11MigrationPreservesAmbiguousSettingsOperationAndBlocksSuccessor() async throws {
        let path = temporaryDatabasePath()
        let profile = Phase1BFixture.profile()
        let earlier = SynchronizationOperation(
            id: UUID(),
            profileID: profile.id,
            entityType: .settings,
            entityID: profile.id,
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: 1,
            localRevision: 2,
            state: .failedRecoverable,
            attemptCount: 1,
            nextAttemptAt: nil,
            lastErrorCategory: .network,
            createdAt: Phase1BFixture.now,
            updatedAt: Phase1BFixture.now
        )
        let superseded = SynchronizationOperation(
            id: UUID(),
            profileID: profile.id,
            entityType: .settings,
            entityID: profile.id,
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: 0,
            localRevision: 1,
            state: .deleted,
            attemptCount: 1,
            nextAttemptAt: nil,
            lastErrorCategory: .network,
            createdAt: Phase1BFixture.now.addingTimeInterval(-1),
            updatedAt: Phase1BFixture.now
        )
        let later = SynchronizationOperation(
            id: UUID(),
            profileID: profile.id,
            entityType: .settings,
            entityID: profile.id,
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: 2,
            localRevision: 3,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: Phase1BFixture.now.addingTimeInterval(1),
            updatedAt: Phase1BFixture.now
        )
        do {
            let queue = try DatabaseQueue(path: path)
            try LocalSchema.migrator().migrate(queue, upTo: "v11_bedtime_reminder_preference")
            try await queue.write { db in
                try LocalProfileRecord(profile).insert(db)
                try AppSettingsRecord(Phase1BFixture.settings()).insert(db)
                try SynchronizationOperationRecord(superseded).insert(db)
                try SynchronizationOperationRecord(earlier).insert(db)
                try SynchronizationOperationRecord(later).insert(db)
            }
        }
        let database = try LocalDatabase(path: path)
        let version = try await database.schemaVersion()
        XCTAssertEqual(version, LocalSchema.currentVersion)
        let operations = try await database.operations(profileID: profile.id)
        XCTAssertEqual(operations.count, 3)
        XCTAssertEqual(operations[0].id, superseded.id)
        XCTAssertEqual(operations[0].state, .conflicted)
        XCTAssertEqual(operations[1].id, earlier.id)
        XCTAssertEqual(operations[1].idempotencyKey, earlier.idempotencyKey)
        XCTAssertEqual(operations[1].state, .conflicted)
        XCTAssertEqual(operations[1].lastErrorCategory, .conflict)
        XCTAssertEqual(operations[2], later)
        let claimed = try await database.claimNextOperation(
            profileID: profile.id,
            now: Phase1BFixture.now.addingTimeInterval(120)
        )
        XCTAssertNil(claimed)
    }

    func testInitialRemoteUpsertIsIdempotentUntilAcknowledged() async throws {
        let database = try await seededDatabase()
        let operation = SynchronizationOperation(
            id: UUID(),
            profileID: Phase1BFixture.profileID,
            entityType: .profile,
            entityID: Phase1BFixture.profileID,
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: 0,
            localRevision: 1,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: Phase1BFixture.now,
            updatedAt: Phase1BFixture.now
        )

        try await database.enqueueInitialUpsertIfNeeded(operation)
        var duplicate = operation
        duplicate = SynchronizationOperation(
            id: UUID(),
            profileID: duplicate.profileID,
            entityType: duplicate.entityType,
            entityID: duplicate.entityID,
            operation: duplicate.operation,
            idempotencyKey: UUID(),
            baseRevision: duplicate.baseRevision,
            localRevision: duplicate.localRevision,
            state: duplicate.state,
            attemptCount: duplicate.attemptCount,
            nextAttemptAt: duplicate.nextAttemptAt,
            lastErrorCategory: duplicate.lastErrorCategory,
            createdAt: duplicate.createdAt,
            updatedAt: duplicate.updatedAt
        )
        try await database.enqueueInitialUpsertIfNeeded(duplicate)

        let operations = try await database.operations(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(operations.filter { $0.entityType == .profile }.count, 1)
    }

    func testLatestUpsertSupersedesOlderPendingRevision() async throws {
        let database = try await seededDatabase()
        let first = Phase1BFixture.operation()
        try await database.enqueueLatestUpsert(first)
        let second = SynchronizationOperation(
            id: UUID(),
            profileID: first.profileID,
            entityType: first.entityType,
            entityID: first.entityID,
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: 1,
            localRevision: 2,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: Phase1BFixture.now.addingTimeInterval(1),
            updatedAt: Phase1BFixture.now.addingTimeInterval(1)
        )
        try await database.enqueueLatestUpsert(second)

        let operations = try await database.operations(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(operations.first(where: { $0.id == first.id })?.state, .deleted)
        XCTAssertEqual(operations.first(where: { $0.id == second.id })?.state, .pending)
    }

    func testDelayedHapticsEnqueuePreservesNewerPartnerPreferences() async throws {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        var profile = Phase1BFixture.profile()
        profile.ownership = .accountLinked
        profile.accountUserID = Phase1BFixture.userID
        profile.accountLinkState = .linked
        let initial = Phase1BFixture.settings()
        try await database.createProfile(profile, settings: initial)

        var haptics = initial
        haptics.hapticsEnabled.toggle()
        haptics.revision += 1
        try await database.saveSettings(haptics)
        var latest = haptics
        latest.defaultSleepSupport = .longSleepAid
        latest.revision += 1
        let contact = try XCTUnwrap(PartnerContact(name: "Alex Example", phoneNumber: "2025550199"))
        func operation(_ revision: Int64) -> SynchronizationOperation {
            SynchronizationOperation(
                id: UUID(),
                profileID: profile.id,
                entityType: .settings,
                entityID: profile.id,
                operation: .upsert,
                idempotencyKey: UUID(),
                baseRevision: revision - 1,
                localRevision: revision,
                state: .pending,
                attemptCount: 0,
                nextAttemptAt: nil,
                lastErrorCategory: nil,
                createdAt: Phase1BFixture.now,
                updatedAt: Phase1BFixture.now
            )
        }
        let older = operation(haptics.revision)
        let newer = operation(latest.revision)
        try await database.savePartnerCallPreferences(
            latest,
            contact: contact,
            userID: Phase1BFixture.userID,
            operation: newer
        )
        try await database.enqueueLatestUpsert(older)

        let stored = try await database.settings(profileID: profile.id)
        let storedContact = try await database.partnerContact(profileID: profile.id)
        let operations = try await database.operations(profileID: profile.id)
        let operationStates = operations.map { "revision=\($0.localRevision) state=\($0.state.rawValue)" }
        print("B52B1 operations: \(operationStates.joined(separator: ", "))")
        XCTAssertEqual(stored, latest)
        XCTAssertEqual(storedContact, contact)
        let current = try XCTUnwrap(operations.first { $0.id == newer.id && $0.state == .pending })
        let payload = try await LocalDatabaseOutboundPayloadProvider(database: database).payload(
            for: current, authenticatedUserID: Phase1BFixture.userID
        )
        guard case let .settings(dto) = payload else { return XCTFail("Expected settings payload") }
        XCTAssertEqual(dto.revision, latest.revision)
        XCTAssertEqual(dto.hapticsEnabled, latest.hapticsEnabled)
        XCTAssertEqual(dto.defaultSleepSupport, latest.defaultSleepSupport.rawValue)
    }

    func testCleanDatabaseCreationAndCoreCRUD() async throws {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        try await database.createProfile(Phase1BFixture.profile(), settings: Phase1BFixture.settings())

        let version = try await database.schemaVersion()
        let profile = try await database.profile(id: Phase1BFixture.profileID)
        let settings = try await database.settings(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(version, LocalSchema.currentVersion)
        XCTAssertEqual(profile, Phase1BFixture.profile())
        XCTAssertEqual(settings, Phase1BFixture.settings())
    }

    func testRelaunchPersistence() async throws {
        let path = temporaryDatabasePath()
        var database: LocalDatabase? = try LocalDatabase(path: path)
        try await database?.createProfile(Phase1BFixture.profile(), settings: Phase1BFixture.settings())
        try await database?.submitCheckIn(Phase1BFixture.checkIn(), draftID: nil)
        database = nil

        let reopened = try LocalDatabase(path: path)
        let checkIns = try await reopened.checkIns(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(checkIns, [Phase1BFixture.checkIn()])
    }

    func testPartnerContactPersistsLocallyForTheAuthenticatedProfile() async throws {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        var profile = Phase1BFixture.profile()
        profile.ownership = .accountLinked
        profile.accountUserID = Phase1BFixture.userID
        profile.accountLinkState = .linked
        try await database.createProfile(profile, settings: Phase1BFixture.settings())

        let contact = try XCTUnwrap(PartnerContact(name: "Alex", phoneNumber: "+1 555 123 4567"))
        try await database.savePartnerContact(
            contact,
            profileID: profile.id,
            authenticatedUserID: Phase1BFixture.userID
        )
        let storedContact = try await database.partnerContact(profileID: profile.id)
        XCTAssertEqual(storedContact, contact)

        try await database.deletePartnerContact(
            profileID: profile.id,
            authenticatedUserID: Phase1BFixture.userID
        )
        let deletedContact = try await database.partnerContact(profileID: profile.id)
        XCTAssertNil(deletedContact)
    }

    func testPartnerPreferencesRollbackIfSyncOperationCannotBeQueued() async throws {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        var profile = Phase1BFixture.profile()
        profile.ownership = .accountLinked
        profile.accountUserID = Phase1BFixture.userID
        profile.accountLinkState = .linked
        let original = Phase1BFixture.settings()
        try await database.createProfile(profile, settings: original)

        let originalContact = try XCTUnwrap(PartnerContact(name: nil, phoneNumber: "2025550199"))
        try await database.savePartnerContact(
            originalContact,
            profileID: profile.id,
            authenticatedUserID: Phase1BFixture.userID
        )
        var edited = original
        edited.defaultSleepSupport = .longSleepAid
        edited.revision += 1
        let duplicateOperation = SynchronizationOperation(
            id: UUID(),
            profileID: profile.id,
            entityType: .settings,
            entityID: profile.id,
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: original.revision,
            localRevision: edited.revision,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: Phase1BFixture.now,
            updatedAt: Phase1BFixture.now
        )
        try await database.enqueueLatestUpsert(duplicateOperation)

        await XCTAssertThrowsErrorAsync {
            try await database.savePartnerCallPreferences(
                edited,
                contact: nil,
                userID: Phase1BFixture.userID,
                operation: duplicateOperation
            )
        }

        let savedSettings = try await database.settings(profileID: profile.id)
        let savedContact = try await database.partnerContact(profileID: profile.id)
        let operations = try await database.operations(profileID: profile.id)
        XCTAssertEqual(savedSettings, original)
        XCTAssertEqual(savedContact, originalContact)
        XCTAssertEqual(operations.first(where: { $0.id == duplicateOperation.id })?.state, .pending)
    }

    func testTransactionalProfileAndSettingsCreationRollsBack() async throws {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        var invalid = Phase1BFixture.settings()
        invalid.revision = 0

        await XCTAssertThrowsErrorAsync {
            try await database.createProfile(Phase1BFixture.profile(), settings: invalid)
        }
        let profile = try await database.profile(id: Phase1BFixture.profileID)
        XCTAssertNil(profile)
    }

    func testAlarmCatalogAndCacheCRUD() async throws {
        let database = try await seededDatabase()
        let alarm = AlarmPreference(
            id: Phase1BFixture.entityID,
            profileID: Phase1BFixture.profileID,
            systemAlarmID: nil,
            alarmSoundFileName: "SPCWakeUpGentleLoop.caf",
            localHour: 22,
            localMinute: 30,
            weekdaysMask: 62,
            snoozeMinutes: 10,
            enabledIntent: true,
            systemState: .notScheduled,
            lastScheduleResult: .none,
            createdAt: Phase1BFixture.now,
            updatedAt: Phase1BFixture.now,
            revision: 1
        )
        try await database.saveAlarm(alarm)
        let alarms = try await database.alarms(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(alarms, [alarm])

        let catalog = AudioCatalogItem(
            id: "synthetic-audio",
            version: 1,
            localeIdentifier: "en",
            integritySHA256: String(repeating: "a", count: 64),
            byteCount: 10,
            durationMilliseconds: 1000,
            provenanceReference: "TEST-AUDIO",
            rightsReference: "TEST-RIGHTS",
            approvalReference: "TEST-APPROVAL"
        )
        let cache = AudioCacheMetadata(
            assetID: catalog.id,
            catalogVersion: 1,
            state: .verified,
            relativeFileName: "synthetic.bin",
            verifiedAt: Phase1BFixture.now,
            byteCount: 10
        )
        try await database.saveAudioCatalogItem(catalog)
        try await database.saveAudioCacheMetadata(cache)
        let storedCatalog = try await database.audioCatalogItem(id: catalog.id)
        let storedCache = try await database.audioCacheMetadata(assetID: catalog.id)
        XCTAssertEqual(storedCatalog, catalog)
        XCTAssertEqual(storedCache, cache)
    }

    func testAlarmScheduleRoundTripUpdateAndTombstoneDelete() async throws {
        let database = try await seededDatabase()
        let scheduleID = Phase1BFixture.uuid("a0000000-0000-4000-8000-000000000001")
        let tombstoneID = Phase1BFixture.uuid("a0000000-0000-4000-8000-000000000002")
        let operationID = Phase1BFixture.uuid("a0000000-0000-4000-8000-000000000003")
        let idempotencyKey = Phase1BFixture.uuid("a0000000-0000-4000-8000-000000000004")
        let schedule = AlarmSchedule(
            id: scheduleID,
            profileID: Phase1BFixture.profileID,
            name: "Work nights",
            kind: .sleep,
            bedtimeHour: 22,
            bedtimeMinute: 30,
            wakeHour: 6,
            wakeMinute: 30,
            weekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            wakeReminderLeadMinutes: 10,
            wakeAudio: .defaultBundled,
            isEnabled: true,
            sortOrder: 2,
            createdAt: Phase1BFixture.now,
            updatedAt: Phase1BFixture.now
        )

        let stored = try await database.saveAlarmSchedule(
            schedule,
            profileID: Phase1BFixture.profileID
        )
        XCTAssertEqual(stored.revision, 1)
        let insertedSchedules = try await database.alarmSchedules(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(insertedSchedules, [stored])

        var changed = stored
        changed.name = "Updated work nights"
        let updated = try await database.saveAlarmSchedule(
            changed,
            profileID: Phase1BFixture.profileID
        )
        XCTAssertEqual(updated.revision, 2)
        XCTAssertEqual(updated.createdAt, stored.createdAt)
        XCTAssertEqual(updated.name, "Updated work nights")

        try await database.deleteAlarmSchedule(
            id: scheduleID,
            profileID: Phase1BFixture.profileID,
            date: Phase1BFixture.now.addingTimeInterval(60),
            tombstoneID: tombstoneID,
            operationID: operationID,
            idempotencyKey: idempotencyKey
        )
        let deletedSchedules = try await database.alarmSchedules(profileID: Phase1BFixture.profileID)
        XCTAssertTrue(deletedSchedules.isEmpty)
        let tombstone = try await database.tombstone(
            id: tombstoneID,
            profileID: Phase1BFixture.profileID
        )
        XCTAssertEqual(tombstone?.entityType, .alarm)
        XCTAssertEqual(tombstone?.entityID, scheduleID)
        XCTAssertEqual(tombstone?.deletedRevision, 3)
        let operation = try await database.operations(profileID: Phase1BFixture.profileID).first
        XCTAssertEqual(operation?.entityType, .tombstone)
        XCTAssertEqual(operation?.entityID, tombstoneID)
        XCTAssertEqual(operation?.localRevision, 3)
        XCTAssertEqual(operation?.idempotencyKey, idempotencyKey)
    }

    func testAlarmScheduleSnoozeMinutesPersistenceAndNullability() async throws {
        let database = try await seededDatabase()
        let scheduleID = Phase1BFixture.uuid("a0000000-0000-4000-8000-000000000021")
        var schedule = AlarmSchedule(
            id: scheduleID,
            profileID: Phase1BFixture.profileID,
            name: "Snooze Test",
            kind: .sleep,
            bedtimeHour: 22,
            bedtimeMinute: 30,
            wakeHour: 6,
            wakeMinute: 30,
            weekdaysMask: 0b0111_1111,
            snoozeMinutes: 10
        )

        let saved = try await database.saveAlarmSchedule(schedule, profileID: Phase1BFixture.profileID)
        XCTAssertEqual(saved.snoozeMinutes, 10)

        let fetched = try await database.alarmSchedule(id: scheduleID, profileID: Phase1BFixture.profileID)
        XCTAssertEqual(fetched?.snoozeMinutes, 10)

        // Directly assert SQLite column value
        try await database.pool.read { db in
            let row = try Row.fetchOne(
                db,
                sql: "SELECT snoozeMinutes FROM alarm_preferences WHERE id = ?",
                arguments: [scheduleID.uuidString]
            )
            let value: Int? = row?["snoozeMinutes"]
            XCTAssertEqual(value, 10)
        }

        // Verify snoozeMinutes: nil is also valid and persists as SQLite NULL
        schedule.snoozeMinutes = nil
        let savedNil = try await database.saveAlarmSchedule(schedule, profileID: Phase1BFixture.profileID)
        XCTAssertNil(savedNil.snoozeMinutes)

        let fetchedNil = try await database.alarmSchedule(id: scheduleID, profileID: Phase1BFixture.profileID)
        XCTAssertNil(fetchedNil?.snoozeMinutes)

        try await database.pool.read { db in
            let row = try Row.fetchOne(
                db,
                sql: "SELECT snoozeMinutes FROM alarm_preferences WHERE id = ?",
                arguments: [scheduleID.uuidString]
            )
            let value: Int? = row?["snoozeMinutes"]
            XCTAssertNil(value)
        }

        // Verify other valid options (5 and 15) persist correctly
        schedule.snoozeMinutes = 5
        let saved5 = try await database.saveAlarmSchedule(schedule, profileID: Phase1BFixture.profileID)
        XCTAssertEqual(saved5.snoozeMinutes, 5)

        schedule.snoozeMinutes = 15
        let saved15 = try await database.saveAlarmSchedule(schedule, profileID: Phase1BFixture.profileID)
        XCTAssertEqual(saved15.snoozeMinutes, 15)

        // Verify SQLite CHECK constraint rejects invalid values (e.g. 9)
        do {
            try await database.pool.write { db in
                try db.execute(
                    sql: "UPDATE alarm_preferences SET snoozeMinutes = 9 WHERE id = ?",
                    arguments: [scheduleID.uuidString]
                )
            }
            XCTFail("Expected SQLite CHECK constraint violation for snoozeMinutes = 9")
        } catch let error as DatabaseError {
            XCTAssertEqual(error.resultCode, .SQLITE_CONSTRAINT)
        }
    }

    func testAlarmSchedulePersistenceEnforcesEightScheduleLimit() async throws {
        let database = try await seededDatabase()
        for index in 0 ..< AlarmSchedule.maximumCount {
            let schedule = AlarmSchedule(
                name: "Schedule \(index)",
                kind: .wakeOnlyRecurring,
                bedtimeHour: nil,
                bedtimeMinute: nil,
                wakeHour: 1,
                wakeMinute: index,
                weekdaysMask: 0b0000_0001,
                oneTimeDate: nil,
                bedtimeReminderLeadMinutes: nil,
                wakeReminderLeadMinutes: nil
            )
            _ = try await database.saveAlarmSchedule(
                schedule,
                profileID: Phase1BFixture.profileID
            )
        }

        let schedules = try await database.alarmSchedules(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(schedules.count, AlarmSchedule.maximumCount)
        await XCTAssertThrowsErrorAsync {
            _ = try await database.saveAlarmSchedule(
                AlarmSchedule(
                    name: "Ninth schedule",
                    kind: .wakeOnlyRecurring,
                    bedtimeHour: nil,
                    bedtimeMinute: nil,
                    wakeHour: 2,
                    wakeMinute: 0,
                    weekdaysMask: 0b0000_0001,
                    bedtimeReminderLeadMinutes: nil,
                    wakeReminderLeadMinutes: nil
                ),
                profileID: Phase1BFixture.profileID
            )
        }
    }

    func testDraftRetentionPurgesAfterSevenDays() async throws {
        let database = try await seededDatabase()
        let oldDraft = CheckInDraft(
            id: Phase1BFixture.entityID,
            profileID: Phase1BFixture.profileID,
            reportedForLocalDate: "2026-07-20",
            reportedTimezoneID: "UTC",
            occurrence: nil,
            perceivedIntensity: nil,
            presentState: nil,
            note: nil,
            draftUpdatedAt: Phase1BFixture.now.addingTimeInterval(-8 * 86400)
        )
        try await database.saveDraft(oldDraft)
        let drafts = try await database.drafts(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(drafts, [oldDraft])
        let count = try await database.purgeDrafts(
            olderThan: Phase1BFixture.now.addingTimeInterval(-7 * 86400)
        )
        XCTAssertEqual(count, 1)
    }

    func testSubmittedCheckInConstraints() async throws {
        let database = try await seededDatabase()
        var invalid = Phase1BFixture.checkIn()
        invalid.occurrence = .no
        invalid.perceivedIntensity = .severe
        await XCTAssertThrowsErrorAsync {
            try await database.submitCheckIn(invalid, draftID: nil)
        }

        var longNote = Phase1BFixture.checkIn()
        longNote.note = String(repeating: "x", count: 501)
        await XCTAssertThrowsErrorAsync {
            try await database.submitCheckIn(longNote, draftID: nil)
        }

        let expected = Phase1BFixture.checkIn()
        try await database.submitCheckIn(expected, draftID: nil)
        let stored = try await database.checkIn(
            id: expected.id,
            profileID: expected.profileID
        )
        XCTAssertEqual(stored?.spcOutcome, .calmer)
        XCTAssertEqual(stored?.postEpisodeSupport, .calmingAudio)
        XCTAssertNil(stored?.sleepHelpOutcome)
    }

    func testIndividualDeletionCreatesTombstoneAndStableQueueOperation() async throws {
        let database = try await seededDatabase()
        try await database.submitCheckIn(Phase1BFixture.checkIn(), draftID: nil)
        try await database.deleteCheckIn(
            DeleteCheckInRequest(
                id: Phase1BFixture.entityID,
                profileID: Phase1BFixture.profileID,
                date: Phase1BFixture.now.addingTimeInterval(60),
                tombstoneID: Phase1BFixture.uuid(
                    "66666666-6666-4666-8666-666666666666"
                ),
                operationID: Phase1BFixture.operationID,
                idempotencyKey: Phase1BFixture.key
            )
        )

        let visible = try await database.checkIns(profileID: Phase1BFixture.profileID)
        XCTAssertTrue(visible.isEmpty)
        let includingDeleted = try await database.checkIns(
            profileID: Phase1BFixture.profileID,
            includeDeleted: true
        )
        XCTAssertNotNil(includingDeleted.first?.deletedAt)
        let operations = try await database.operations(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(operations.count, 1)
        XCTAssertEqual(
            operations.first?.entityID,
            Phase1BFixture.uuid("66666666-6666-4666-8666-666666666666")
        )
        XCTAssertEqual(operations.first?.idempotencyKey, Phase1BFixture.key)
        let tombstones = try await database.tombstones(profileID: Phase1BFixture.profileID)
        XCTAssertEqual(tombstones.count, 1)
        try await database.acknowledgeTombstone(
            id: tombstones[0].id,
            at: Phase1BFixture.now.addingTimeInterval(120),
            purgeAfter: Phase1BFixture.now.addingTimeInterval(31 * 86400)
        )
        let acknowledged = try await database.tombstones(profileID: Phase1BFixture.profileID)
        XCTAssertNotNil(acknowledged[0].acknowledgedAt)
    }

    func testRevisionPolicyAndExportMetadataCRUD() async throws {
        let database = try await seededDatabase()
        let revision = EntityRevision(
            profileID: Phase1BFixture.profileID,
            entityType: .checkIn,
            entityID: Phase1BFixture.entityID,
            localRevision: 1,
            acknowledgedRemoteRevision: 1,
            lastRemoteMutationID: Phase1BFixture.operationID
        )
        let notice = PolicyNoticeState(
            profileID: Phase1BFixture.profileID,
            noticeKind: "privacy",
            version: "2026-07",
            seenAt: Phase1BFixture.now
        )
        let export = ExportMetadata(
            id: Phase1BFixture.operationID,
            profileID: Phase1BFixture.profileID,
            generatedAt: Phase1BFixture.now,
            expiresAt: Phase1BFixture.now.addingTimeInterval(86400),
            scope: .localOnly,
            manifestVersion: 1
        )

        try await database.saveEntityRevision(revision)
        try await database.savePolicyNotice(notice)
        try await database.saveExportMetadata(export)

        let storedRevision = try await database.entityRevision(
            profileID: Phase1BFixture.profileID,
            entityType: .checkIn,
            entityID: Phase1BFixture.entityID
        )
        let storedNotice = try await database.policyNotice(
            profileID: Phase1BFixture.profileID,
            kind: "privacy"
        )
        let storedExports = try await database.exportMetadata(
            profileID: Phase1BFixture.profileID
        )
        XCTAssertEqual(storedRevision, revision)
        XCTAssertEqual(storedNotice, notice)
        XCTAssertEqual(storedExports, [export])
    }

    func testOnlyOneLocalProfileCanExistPerInstallation() async throws {
        let database = try await seededDatabase()
        let secondID = Phase1BFixture.uuid("99999999-9999-4999-8999-999999999999")
        let second = LocalProfile(
            id: secondID,
            createdAt: Phase1BFixture.now,
            onboardingCompletedAt: nil,
            productNoticeVersion: "v1",
            productNoticeSeenAt: Phase1BFixture.now,
            ownership: .guestLocal,
            accountUserID: nil,
            accountLinkState: .localOnly
        )
        var settings = Phase1BFixture.settings()
        settings = AppSettings(
            profileID: secondID,
            preferredGroundingAssetID: settings.preferredGroundingAssetID,
            preferredModality: settings.preferredModality,
            hapticsEnabled: settings.hapticsEnabled,
            lastSelectedHistoryPeriod: settings.lastSelectedHistoryPeriod,
            diagnosticsEnabled: settings.diagnosticsEnabled,
            updatedAt: settings.updatedAt,
            revision: settings.revision
        )
        await XCTAssertThrowsErrorAsync {
            try await database.createProfile(second, settings: settings)
        }
    }

    func testWriteFailureDoesNotDestroyPriorDataAndRelaunchRecovers() async throws {
        let path = temporaryDatabasePath()
        let healthy = try LocalDatabase(path: path)
        try await healthy.createProfile(Phase1BFixture.profile(), settings: Phase1BFixture.settings())

        let failing = try LocalDatabase(path: path, writeFault: FailingLocalWrite())
        await XCTAssertThrowsErrorAsync {
            try await failing.saveSettings(Phase1BFixture.settings(revision: 2))
        }

        let reopened = try LocalDatabase(path: path)
        let revision = try await reopened.settings(profileID: Phase1BFixture.profileID)?.revision
        XCTAssertEqual(revision, 1)
    }

    func testUnsupportedNewerSchemaFailsWithoutReset() throws {
        let path = temporaryDatabasePath()
        let queue = try DatabaseQueue(path: path)
        try queue.write { database in
            try database.execute(
                sql: """
                CREATE TABLE spc_schema_metadata (
                    singleton INTEGER PRIMARY KEY,
                    schema_version INTEGER NOT NULL
                );
                INSERT INTO spc_schema_metadata VALUES (1, 99);
                CREATE TABLE preserved_user_data (value TEXT);
                INSERT INTO preserved_user_data VALUES ('preserve');
                """
            )
        }
        XCTAssertThrowsError(try LocalDatabase(path: path)) { error in
            XCTAssertEqual(
                error as? LocalDatabaseError,
                .unsupportedNewerSchema(found: 99, supported: LocalSchema.currentVersion)
            )
        }
        let preserved = try queue.read {
            try String.fetchOne($0, sql: "SELECT value FROM preserved_user_data")
        }
        XCTAssertEqual(preserved, "preserve")
    }

    func testCorruptDatabaseIsNotSilentlyDeleted() throws {
        let url = URL(fileURLWithPath: temporaryDatabasePath())
        let bytes = Data("not-a-sqlite-database".utf8)
        try bytes.write(to: url)

        XCTAssertThrowsError(try LocalDatabase(path: url.path))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
}
