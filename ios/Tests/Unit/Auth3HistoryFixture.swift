import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

/// Install the real schema prefix before inserting any historical rows.
enum Auth3HistoryFixture: Sendable {
    case schedules
    case reminders(Bool)
    case replay

    var version: Int {
        switch self {
        case .schedules: 10
        case .reminders: 11
        case .replay: 12
        }
    }

    private var lastMigration: String {
        switch self {
        case .schedules: "v10_alarm_schedules"
        case .reminders: "v11_bedtime_reminder_preference"
        case .replay: "v12_settings_replay"
        }
    }

    var settings: AppSettings {
        var value = Phase1BFixture.settings(revision: 6)
        if case let .reminders(enabled) = self {
            value.bedtimeRemindersEnabled = enabled
        }
        return value
    }

    private func operations() -> [SynchronizationOperation] {
        func operation(
            _ state: SynchronizationState,
            revision: Int64,
            attempts: Int = 1,
            type: SyncEntityType = .settings
        ) -> SynchronizationOperation {
            let time = Phase1BFixture.now.addingTimeInterval(Double(revision))
            return SynchronizationOperation(
                id: UUID(),
                profileID: Phase1BFixture.profileID,
                entityType: type,
                entityID: Phase1BFixture.profileID,
                operation: .upsert,
                idempotencyKey: UUID(),
                baseRevision: revision - 1,
                localRevision: revision,
                state: state,
                attemptCount: attempts,
                nextAttemptAt: attempts > 0 && version < 12 ? time.addingTimeInterval(60) : nil,
                lastErrorCategory: state == .authRequired ? .authentication :
                    (state == .failedRecoverable ? .network : nil),
                createdAt: time,
                updatedAt: time
            )
        }

        switch self {
        case .schedules:
            return [operation(.failedRecoverable, revision: 1), operation(.pending, revision: 6, attempts: 0)]
        case .reminders:
            return [
                operation(.deleted, revision: 2),
                operation(.pending, revision: 3, attempts: 2),
                operation(.failedRecoverable, revision: 4),
                operation(.syncing, revision: 5),
                operation(.pending, revision: 6, attempts: 0),
            ]
        case .replay:
            return [operation(.syncing, revision: 1, type: .profile), operation(.authRequired, revision: 6)]
        }
    }

    func seed(_ site: Auth3Site) async throws -> [SynchronizationOperation] {
        try site.requireFresh()
        let work = operations()
        try populate(site, work: work)
        return work
    }

    /// Opening LocalDatabase here would upgrade the historical source before it is observed.
    private struct V12Request: Encodable {
        let id: UUID
        let profileID: UUID
        let entityID: UUID
        let idempotencyKey: UUID
        let baseRevision: Int64
        let localRevision: Int64
        let operationKind: SyncOperationKind
        let outboundBaseRevision: Int64
        let payload: RemoteSettingsDTO
    }

    private func frozenRequest(_ operation: SynchronizationOperation) throws -> Data {
        let value = settings
        let snapshot = V12Request(
            id: operation.id,
            profileID: operation.profileID,
            entityID: operation.entityID,
            idempotencyKey: operation.idempotencyKey,
            baseRevision: operation.baseRevision,
            localRevision: operation.localRevision,
            operationKind: operation.operation,
            outboundBaseRevision: 3,
            payload: RemoteSettingsDTO(
                id: value.profileID,
                ownerUserID: Phase1BFixture.userID,
                preferredGroundingAssetID: nil,
                preferredModality: value.preferredModality.rawValue,
                hapticsEnabled: value.hapticsEnabled,
                defaultSleepSupport: value.defaultSleepSupport.rawValue,
                defaultPostEpisodeSupport: value.defaultPostEpisodeSupport.rawValue,
                revision: 4
            )
        )
        return try JSONEncoder().encode(snapshot)
    }

    private func populate(_ site: Auth3Site, work: [SynchronizationOperation]) throws {
        let queue = try DatabaseQueue(path: site.url.path)
        defer { XCTAssertNoThrow(try queue.close()) }
        try LocalSchema.migrator().migrate(queue, upTo: lastMigration)
        try queue.write { db in
            var profile = Phase1BFixture.profile()
            profile.ownership = .accountLinked
            profile.accountUserID = Phase1BFixture.userID
            profile.accountLinkState = .linked
            try LocalProfileRecord(profile).insert(db)
            let key = profile.id.uuidString
            let now = Phase1BFixture.now.timeIntervalSince1970
            try AccountBindingRecord(
                profileID: key,
                userID: Phase1BFixture.userID.uuidString,
                provider: "google",
                maskedIdentifier: nil,
                linkedAt: now,
                sessionExpiresAt: now + 3600,
                requiresReauthentication: false
            ).insert(db)
            let columns = try db.columns(in: "app_settings").map(\.name)
            XCTAssertTrue(columns.contains("bedtimeRemindersEnabled") == (version >= 11))
            XCTAssertTrue(try db.tableExists("settings_outbound_requests") == (version == 12))
            if case .schedules = self {
                try db.execute(sql: """
                INSERT INTO app_settings (profileID, preferredModality, hapticsEnabled,
                    lastSelectedHistoryPeriod, updatedAt, revision)
                VALUES (?, 'silent', 0, 'sevenDays', ?, 6)
                """, arguments: [key, now])
            } else {
                try AppSettingsRecord(settings).insert(db)
            }
            for index in 0 ..< 2 {
                try db.execute(sql: """
                INSERT INTO alarm_preferences (id, profileID, localHour, localMinute, weekdaysMask, enabledIntent,
                    systemState, lastScheduleResult, createdAt, updatedAt, revision, scheduleName, sleepHour,
                    sleepMinute, displayOrder)
                VALUES (?, ?, ?, 0, 127, 1, 'notScheduled', 'none', ?, ?, 2, ?, 22, ?, ?)
                """, arguments: [UUID().uuidString, key, index + 6, now, now, "Schedule \(index)", index, index])
            }
            for operation in work {
                try SynchronizationOperationRecord(operation).insert(db)
            }
            if case .replay = self {
                try db.execute(sql: """
                INSERT INTO entity_revisions (profileID, entityType, entityID, localRevision,
                    acknowledgedRemoteRevision, lastRemoteMutationID)
                VALUES (?, 'settings', ?, 6, 3, ?)
                """, arguments: [key, key, UUID().uuidString])
                let operation = try XCTUnwrap(work.last)
                try db.execute(
                    sql: "INSERT INTO settings_outbound_requests (operationID, request) VALUES (?, ?)",
                    arguments: [operation.id.uuidString, frozenRequest(operation)]
                )
            }
        }
        try Data([0x31, 0x32]).write(to: site.marker, options: .withoutOverwriting)
    }
}
