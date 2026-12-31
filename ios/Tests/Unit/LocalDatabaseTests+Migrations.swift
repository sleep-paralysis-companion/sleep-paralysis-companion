import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

extension LocalDatabaseTests {
    func testV13FinalWakeDefaultsOnAndPreservesOffAcrossLegacyWritesAndRelaunch() async throws {
        let path = temporaryDatabasePath()
        let profile = Phase1BFixture.profile()
        let id = UUID()
        let queue = try DatabaseQueue(path: path)
        try LocalSchema.migrator().migrate(queue, upTo: "v12_settings_replay")
        try await queue.write { db in
            try LocalProfileRecord(profile).insert(db)
            try db.execute(sql: """
            INSERT INTO alarm_preferences (id, profileID, localHour, localMinute, weekdaysMask, enabledIntent,
                systemState, lastScheduleResult, createdAt, updatedAt, revision, scheduleName, sleepHour,
                sleepMinute, bedtimeReminderLeadMinutes, prewakeLeadMinutes)
            VALUES (?, ?, 6, 30, 127, 1, 'notScheduled', 'none', 1, 1, 2, 'School', 22, 0, 30, 10)
            """, arguments: [id.uuidString, profile.id.uuidString])
        }
        try queue.close()
        let database = try LocalDatabase(path: path)
        let migrated = try await database.alarmSchedule(id: id, profileID: profile.id)
        var schedule = try XCTUnwrap(migrated)
        XCTAssertTrue(schedule.finalWakeAlarmEnabled)
        XCTAssertEqual(schedule.revision, 2)
        schedule.finalWakeAlarmEnabled = false
        let saved = try await database.saveAlarmSchedule(schedule, profileID: profile.id)
        let preferences = try await database.alarms(profileID: profile.id)
        try await database.saveAlarm(XCTUnwrap(preferences.first))
        let pool = await database.pool
        try pool.close()

        let reopened = try LocalDatabase(path: path)
        let restored = try await reopened.alarmSchedule(id: id, profileID: profile.id)
        let alarm = try XCTUnwrap(restored)
        XCTAssertFalse(alarm.finalWakeAlarmEnabled)
        XCTAssertTrue(alarm.isEnabled)
        XCTAssertEqual(alarm.wakeReminderLeadMinutes, 10)
        XCTAssertEqual(alarm.bedtimeReminderLeadMinutes, 30)
        XCTAssertEqual(alarm.name, "School")
        XCTAssertEqual(alarm.revision, saved.revision)
        XCTAssertEqual(WakeAlarmPlanner.plans(for: alarm).map(\.role), [.gentleAudio])
    }

    func testFinalWakeRoundTripAndLegacySleepScheduleDefault() throws {
        let old = Data("""
        {"sleepHour":22,"sleepMinute":30,"wakeHour":6,"wakeMinute":30,"weekdaysMask":127,
         "reminderLeadMinutes":15,"isEnabled":true}
        """.utf8)
        var legacy = try JSONDecoder().decode(SleepSchedule.self, from: old)
        XCTAssertTrue(legacy.finalWakeAlarmEnabled)
        legacy.finalWakeAlarmEnabled = false
        let stored = try JSONEncoder().encode(legacy)
        let restored = try JSONDecoder().decode(SleepSchedule.self, from: stored)
        XCTAssertEqual(restored, legacy)
        XCTAssertFalse(restored.alarmSchedule.finalWakeAlarmEnabled)
        XCTAssertEqual(SleepSchedule(restored.alarmSchedule), legacy)
        XCTAssertTrue(WakeAlarmPlanner.plans(for: restored.alarmSchedule).isEmpty)
    }

    func testMigrationFromCommittedV1ToCurrentSchema() async throws {
        let path = temporaryDatabasePath()
        let queue = try DatabaseQueue(path: path)
        try LocalSchema.migrator().migrate(queue, upTo: "v1_core_local_data")

        let migrated = try LocalDatabase(path: path)
        let version = try await migrated.schemaVersion()
        XCTAssertEqual(version, LocalSchema.currentVersion)
    }

    func testMigrationFromCommittedV2ToCurrentSchema() async throws {
        let path = temporaryDatabasePath()
        let queue = try DatabaseQueue(path: path)
        try LocalSchema.migrator().migrate(queue, upTo: "v2_sync_security_foundation")

        let migrated = try LocalDatabase(path: path)
        let version = try await migrated.schemaVersion()
        XCTAssertEqual(version, LocalSchema.currentVersion)
    }

    func testMigrationFromCommittedV3ToCurrentSchemaPreservesNoFabricatedPersonaData() async throws {
        let path = temporaryDatabasePath()
        let queue = try DatabaseQueue(path: path)
        try LocalSchema.migrator().migrate(queue, upTo: "v3_persona_and_local_personal_audio")

        let migrated = try LocalDatabase(path: path)
        var profile = Phase1BFixture.profile()
        profile.ownership = .accountLinked
        profile.accountUserID = Phase1BFixture.userID
        profile.accountLinkState = .linked
        try await migrated.createProfile(profile, settings: Phase1BFixture.settings())
        let version = try await migrated.schemaVersion()
        let persona = try await migrated.personaAnswerAggregate(
            profileID: Phase1BFixture.profileID,
            authenticatedUserID: Phase1BFixture.userID
        )
        XCTAssertEqual(version, LocalSchema.currentVersion)
        XCTAssertNil(persona)
    }

    func testMigrationFromCommittedV10ToCurrentSchemaPreservesProfileAndDefaultsBedtimeRemindersOn() async throws {
        let path = temporaryDatabasePath()
        let profileID = try XCTUnwrap(UUID(uuidString: "11111111-2222-4333-8444-555555555555"))
        let accountUserID = try XCTUnwrap(UUID(uuidString: "99999999-8888-4777-8666-555555555555"))
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let noticeSeenAt = Date(timeIntervalSince1970: 1_700_000_060)
        let onboardingCompletedAt = Date(timeIntervalSince1970: 1_700_000_120)
        let settingsUpdatedAt = Date(timeIntervalSince1970: 1_700_000_500)

        let seededProfile = LocalProfile(
            id: profileID,
            createdAt: createdAt,
            onboardingCompletedAt: onboardingCompletedAt,
            productNoticeVersion: "2026.08",
            productNoticeSeenAt: noticeSeenAt,
            ownership: .accountLinked,
            accountUserID: accountUserID,
            accountLinkState: .linked,
            displayName: "Night Owl",
            revision: 4
        )

        do {
            let seedQueue = try DatabaseQueue(path: path)
            try LocalSchema.migrator().migrate(seedQueue, upTo: "v10_alarm_schedules")

            let (v10Version, v10Columns) = try await seedQueue.read { database in
                let version = try Int.fetchOne(
                    database,
                    sql: "SELECT schema_version FROM spc_schema_metadata WHERE singleton = 1"
                )
                let columns = try database.columns(in: "app_settings").map(\.name)
                return (version, columns)
            }
            XCTAssertEqual(v10Version, 10)
            XCTAssertFalse(v10Columns.contains("bedtimeRemindersEnabled"))

            try await seedQueue.write { database in
                try LocalProfileRecord(seededProfile).insert(database)
                try database.execute(
                    sql: """
                    INSERT INTO app_settings (
                        profileID,
                        preferredGroundingAssetID,
                        preferredModality,
                        hapticsEnabled,
                        lastSelectedHistoryPeriod,
                        diagnosticsEnabled,
                        defaultSleepSupport,
                        defaultPostEpisodeSupport,
                        updatedAt,
                        revision
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        profileID.uuidString,
                        "calm-grounding-v2",
                        GroundingModality.visual.rawValue,
                        false,
                        HistoryPeriod.thirtyDays.rawValue,
                        true,
                        DefaultEpisodeSupport.longSleepAid.rawValue,
                        DefaultEpisodeSupport.partnerVoice.rawValue,
                        settingsUpdatedAt.timeIntervalSince1970,
                        Int64(7),
                    ]
                )
            }
        }

        var database: LocalDatabase? = try LocalDatabase(path: path)
        let version = try await database?.schemaVersion()
        XCTAssertEqual(version, LocalSchema.currentVersion)

        let loadedProfile = try await database?.profile(id: profileID)
        XCTAssertEqual(loadedProfile, seededProfile)

        let loadedSettings = try await database?.settings(profileID: profileID)
        XCTAssertEqual(loadedSettings?.profileID, profileID)
        XCTAssertEqual(loadedSettings?.preferredGroundingAssetID, "calm-grounding-v2")
        XCTAssertEqual(loadedSettings?.preferredModality, .visual)
        XCTAssertEqual(loadedSettings?.hapticsEnabled, false)
        XCTAssertEqual(loadedSettings?.lastSelectedHistoryPeriod, .thirtyDays)
        XCTAssertEqual(loadedSettings?.diagnosticsEnabled, true)
        XCTAssertEqual(loadedSettings?.defaultSleepSupport, .longSleepAid)
        XCTAssertEqual(loadedSettings?.defaultPostEpisodeSupport, .partnerVoice)
        XCTAssertEqual(loadedSettings?.updatedAt, settingsUpdatedAt)
        XCTAssertEqual(loadedSettings?.revision, 7)
        XCTAssertEqual(loadedSettings?.bedtimeRemindersEnabled, true)

        var updatedSettings = try XCTUnwrap(loadedSettings)
        updatedSettings.bedtimeRemindersEnabled = false
        updatedSettings.updatedAt = Date(timeIntervalSince1970: 1_700_000_900)
        updatedSettings.revision = 8
        try await database?.saveSettings(updatedSettings)

        database = nil

        let reopened = try LocalDatabase(path: path)
        let reopenedProfile = try await reopened.profile(id: profileID)
        let reopenedSettings = try await reopened.settings(profileID: profileID)
        XCTAssertEqual(reopenedProfile, seededProfile)
        XCTAssertEqual(reopenedSettings?.bedtimeRemindersEnabled, false)
        XCTAssertEqual(reopenedSettings, updatedSettings)
    }

    func testFreshProfilePersistsOmittedDefaultTrueAndExplicitFalseBedtimeReminders() async throws {
        let defaultPath = temporaryDatabasePath()
        let defaultProfile = Phase1BFixture.profile()
        let omittedPreferenceSettings = AppSettings(
            profileID: defaultProfile.id,
            preferredGroundingAssetID: "calm-grounding-v2",
            preferredModality: .visual,
            hapticsEnabled: false,
            lastSelectedHistoryPeriod: .thirtyDays,
            diagnosticsEnabled: true,
            defaultSleepSupport: .longSleepAid,
            defaultPostEpisodeSupport: .partnerVoice,
            updatedAt: Date(timeIntervalSince1970: 1_700_001_000),
            revision: 2
        )
        let defaultDatabase = try LocalDatabase(path: defaultPath)
        try await defaultDatabase.createProfile(defaultProfile, settings: omittedPreferenceSettings)
        let readBackDefault = try await defaultDatabase.settings(profileID: defaultProfile.id)
        XCTAssertEqual(readBackDefault?.bedtimeRemindersEnabled, true)

        let disabledPath = temporaryDatabasePath()
        let disabledProfile = try LocalProfile(
            id: XCTUnwrap(UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")),
            createdAt: Date(timeIntervalSince1970: 1_700_002_000),
            onboardingCompletedAt: Date(timeIntervalSince1970: 1_700_002_100),
            productNoticeVersion: "2026.08",
            productNoticeSeenAt: Date(timeIntervalSince1970: 1_700_002_050),
            ownership: .guestLocal,
            accountUserID: nil,
            accountLinkState: .localOnly,
            displayName: "Quiet Sleeper",
            revision: 3
        )
        let explicitFalseSettings = AppSettings(
            profileID: disabledProfile.id,
            preferredGroundingAssetID: nil,
            preferredModality: .silent,
            hapticsEnabled: true,
            lastSelectedHistoryPeriod: .all,
            diagnosticsEnabled: false,
            bedtimeRemindersEnabled: false,
            defaultSleepSupport: .quickSleep,
            defaultPostEpisodeSupport: .calmingAudio,
            updatedAt: Date(timeIntervalSince1970: 1_700_002_200),
            revision: 4
        )
        let disabledDatabase = try LocalDatabase(path: disabledPath)
        try await disabledDatabase.createProfile(disabledProfile, settings: explicitFalseSettings)
        let readBackDisabled = try await disabledDatabase.settings(profileID: disabledProfile.id)
        XCTAssertEqual(readBackDisabled?.bedtimeRemindersEnabled, false)
        XCTAssertEqual(readBackDisabled, explicitFalseSettings)
    }

    func testInterruptedMigrationRollsBackItsTransaction() throws {
        let queue = try DatabaseQueue()
        var migrator = DatabaseMigrator()
        migrator.registerMigration("interrupted") { database in
            try database.create(table: "partial_conversion") {
                $0.column("id", .integer).primaryKey()
            }
            throw CocoaError(.fileWriteUnknown)
        }
        XCTAssertThrowsError(try migrator.migrate(queue))
        let tableExists = try queue.read { try $0.tableExists("partial_conversion") }
        XCTAssertFalse(tableExists)
    }

    func seededDatabase() async throws -> LocalDatabase {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        try await database.createProfile(Phase1BFixture.profile(), settings: Phase1BFixture.settings())
        return database
    }
}

func XCTAssertThrowsErrorAsync(
    _ expression: () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await expression()
        XCTFail("Expected an error.", file: file, line: line)
    } catch {
        _ = error
    }
}
