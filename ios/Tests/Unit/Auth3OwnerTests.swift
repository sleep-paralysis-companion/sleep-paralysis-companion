import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

/// Explicit selection of independent stores. No routing, session switch or revocation is implied.
final class Auth3OwnerTests: XCTestCase {
    private typealias Fixture = Phase1BFixture

    func testAlphaBetaAlpha() async throws {
        try await roundTrip(.alpha, visiting: .beta)
    }

    func testBetaAlphaBeta() async throws {
        try await roundTrip(.beta, visiting: .alpha)
    }

    private func roundTrip(_ home: Auth3Owner, visiting away: Auth3Owner) async throws {
        let space = try Auth3Space(self)
        let first = home == .alpha ? space.first : space.second
        let second = away == .alpha ? space.first : space.second
        let original = try await visit(first, as: home, seed: true)
        let initial = try await visit(second, as: away, seed: true)
        let edited = try await visit(second, as: away) { database in
            let schedules = try await database.alarmSchedules(profileID: Fixture.profileID)
            XCTAssertTrue(schedules == [away.schedule], "Schedule association")
            var schedule = away.schedule
            schedule.wakeMinute = 45
            let saved = try await database.saveAlarmSchedule(schedule, profileID: Fixture.profileID)
            XCTAssertTrue(saved.revision == 2 && saved.wakeMinute == 45, "Schedule edit")
        }
        XCTAssertTrue(edited != initial, "Missing edit")
        let untouched = try await visit(first, as: home)
        XCTAssertTrue(untouched == original, "Sibling changed on edit")

        let removed = try await visit(second, as: away) { database in
            let saved = try await database.alarmSchedules(profileID: Fixture.profileID)
            XCTAssertTrue(saved.count == 1 && saved.first?.wakeMinute == 45, "Edit lost on reopen")
            try await database.deleteAlarmSchedule(
                id: Auth3Owner.scheduleID,
                profileID: Fixture.profileID,
                date: Fixture.now.addingTimeInterval(60)
            )
            let schedules = try await database.alarmSchedules(profileID: Fixture.profileID)
            let tombstones = try await database.tombstones(profileID: Fixture.profileID)
            XCTAssertTrue(schedules.isEmpty, "Schedule retained")
            XCTAssertTrue(tombstones.count == 1 && tombstones.first?.entityID == Auth3Owner.scheduleID)
            XCTAssertTrue(tombstones.first?.deletedRevision == 3)
        }
        for _ in 0 ..< 2 {
            let returned = try await visit(first, as: home)
            let reopened = try await visit(second, as: away)
            XCTAssertTrue(returned == original, "Sibling changed on deletion")
            XCTAssertTrue(reopened == removed, "Deletion changed on reopen")
        }
    }

    func testWrongOwnerRefusedAndOriginalRecovers() async throws {
        let site = try Auth3Space(self).first
        let original = try await visit(site, as: .alpha, seed: true)
        let rejected = try await visit(site, as: .alpha) { database in
            let other = Auth3Owner.beta
            let visible = try await database.profileVisibleToSignedInUser(
                profileID: Fixture.profileID,
                userID: other.subject
            )
            XCTAssertTrue(visible == nil, "Wrong owner visibility")
            do {
                _ = try await database.personalAudioClipMetadata(
                    profileID: Fixture.profileID,
                    authenticatedUserID: other.subject
                )
                XCTFail("Wrong owner read")
            } catch PersonaAudioValidationError.wrongAccount {}
            do {
                try await database.deletePersonalAudioClipMetadata(
                    id: Auth3Owner.clipID,
                    profileID: Fixture.profileID,
                    authenticatedUserID: other.subject
                )
                XCTFail("Wrong owner clip removal")
            } catch PersonaAudioValidationError.wrongAccount {}
            do {
                _ = try await database.updateProfileDisplayName(
                    "Other",
                    profileID: Fixture.profileID,
                    userID: other.subject
                )
                XCTFail("Wrong owner edit")
            } catch AuthenticationError.wrongAccount {}
            do {
                try await database.deleteLocalData(expectedUserID: other.subject, expectedProfileID: Fixture.profileID)
                XCTFail("Wrong owner local deletion")
            } catch AuthenticationError.wrongAccount {}
            do {
                try await other.activate(database)
                XCTFail("Wrong owner activation")
            } catch AuthenticationError.wrongAccount {}
        }
        XCTAssertTrue(rejected == original, "Rejection altered stored state")
        let returned = try await visit(site, as: .alpha) { database in
            try await Auth3Owner.alpha.activate(database)
        }
        XCTAssertTrue(returned == original, "Matching owner recovery altered stored state")
    }

    func testSingleInstallationIndexRejectsDistinctProfileAndOwner() async throws {
        let site = try Auth3Space(self).first
        let original = try await visit(site, as: .alpha, seed: true)
        let after = try await visit(site, as: .alpha) { database in
            let other = LocalProfile(
                id: UUID(),
                createdAt: Fixture.now,
                onboardingCompletedAt: nil,
                productNoticeVersion: ProductNotice.currentVersion,
                productNoticeSeenAt: Fixture.now,
                ownership: .accountLinked,
                accountUserID: Auth3Owner.beta.subject,
                accountLinkState: .linked
            )
            do {
                try await database.pool.write { db in
                    try LocalProfileRecord(other).insert(db)
                }
                XCTFail("Second profile inserted")
            } catch let error as DatabaseError {
                XCTAssertTrue(error.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE)
                XCTAssertTrue(error.message?.contains("local_profiles_single_installation") == true)
            }
        }
        XCTAssertTrue(after == original, "Second profile changed store")
    }

    func testObservationDetectsForeignContentWithSameKeysAndCounts() async throws {
        let space = try Auth3Space(self)
        let original = try await visit(space.first, as: .alpha, seed: true)
        _ = try await visit(space.second, as: .beta, seed: true)
        do {
            try space.first.requireExisting()
            let database = try LocalDatabase(path: space.first.url.path)
            let pool = await database.pool
            defer { closePool(pool) }
            XCTAssertThrowsError(try Auth3Observation.read(pool, site: space.second))
            try await database.submitCheckIn(Auth3Owner.beta.checkIn, draftID: nil)
            let substituted = try Auth3Observation.read(pool, site: space.first)
            XCTAssertTrue(substituted.tables.mapValues(\.count) == original.tables.mapValues(\.count))
            XCTAssertTrue(substituted != original, "Foreign check-in missed")
            try await database.submitCheckIn(Auth3Owner.alpha.checkIn, draftID: nil)
            try Auth3Owner.beta.marker.write(to: space.first.marker)
            let swapped = try Auth3Observation.read(pool, site: space.first)
            XCTAssertTrue(swapped.tables == original.tables)
            XCTAssertTrue(swapped != original, "Foreign file marker missed")
        } catch {
            XCTFail("Negative control could not run")
        }
    }

    private func visit(
        _ site: Auth3Site,
        as owner: Auth3Owner,
        seed: Bool = false,
        perform: (LocalDatabase) async throws -> Void = { _ in }
    ) async throws -> Auth3Observation {
        do {
            if seed {
                try site.requireFresh()
            } else {
                try site.requireExisting()
            }
            let database = try LocalDatabase(path: site.url.path)
            let pool = await database.pool
            defer { closePool(pool) }
            if seed {
                try await owner.seed(database, site: site)
            }
            try await perform(database)
            try await verify(database, owner: owner)
            let observation = try Auth3Observation.read(pool, site: site)
            XCTAssertTrue(observation.marker == owner.marker, "File association")
            return observation
        } catch {
            throw Auth3Failure.fixture
        }
    }

    private func closePool(_ pool: DatabasePool) {
        do {
            try pool.close()
        } catch {
            XCTFail("Fixture pool did not close")
        }
    }

    private func verify(_ database: LocalDatabase, owner: Auth3Owner) async throws {
        let profileID = Fixture.profileID
        let profile = try await database.profileVisibleToSignedInUser(profileID: profileID, userID: owner.subject)
        let binding = try await database.accountBinding(profileID: profileID)
        let settings = try await database.settings(profileID: profileID)
        XCTAssertTrue(profile?.accountUserID == owner.subject && binding?.userID == owner.subject, "Owner binding")
        XCTAssertTrue(settings?.bedtimeRemindersEnabled == (owner == .alpha), "Preferences")
        let draft = try await database.questionnaireDraft(profileID: profileID, authenticatedUserID: owner.subject)
        let persona = try await database.personaAnswerAggregate(
            profileID: profileID,
            authenticatedUserID: owner.subject
        )
        if owner == .alpha {
            XCTAssertTrue(draft?.firstUnansweredQuestion == .postEpisodeFeeling && persona == nil, "Draft")
        } else {
            XCTAssertTrue(draft == nil && persona?.derivedPersona == .frequentIntenseNoCalmingPerson, "Completion")
        }
        let clips = try await database.personalAudioClipMetadata(
            profileID: profileID,
            authenticatedUserID: owner.subject
        )
        let selection = try await database.localRecoveryAudioDefault(
            profileID: profileID,
            authenticatedUserID: owner.subject
        )
        XCTAssertTrue(clips == [owner.clip] && selection == .personalClip(Auth3Owner.clipID), "Clip association")
        let entries = try await database.checkIns(profileID: profileID)
        let operations = try await database.operations(profileID: profileID)
        XCTAssertTrue(entries == [owner.checkIn], "Check-in association")
        XCTAssertTrue(operations.filter { $0.id == Fixture.operationID } == [Fixture.operation()], "Pending edit")
    }
}
