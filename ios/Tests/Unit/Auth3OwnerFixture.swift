import Foundation
@testable import SleepParalysisCompanion

/// Same local keys in two independent stores. No URL or subject comes from runtime configuration.
enum Auth3Owner: Sendable {
    case alpha
    case beta

    private typealias Fixture = Phase1BFixture

    static let clipID = Phase1BFixture.uuid("72000000-0000-4000-8000-000000000001")
    static let scheduleID = Phase1BFixture.uuid("72000000-0000-4000-8000-000000000002")

    var subject: UUID {
        self == .alpha ? Fixture.userID : Fixture.uuid("72000000-0000-4000-8000-000000000003")
    }

    var marker: Data {
        Data([self == .alpha ? 1 : 2])
    }

    var checkIn: SubmittedCheckIn {
        Fixture.checkIn(note: self == .alpha ? "alpha" : "beta")
    }

    var clip: PersonalAudioClipMetadata {
        PersonalAudioClipMetadata(
            id: Self.clipID,
            profileID: Fixture.profileID,
            source: self == .alpha ? .imported : .recorded,
            storageFormat: .m4a,
            byteCount: Int64(marker.count),
            durationMilliseconds: nil,
            createdOrImportedAt: Fixture.now,
            availability: .ready,
            protectionVersion: 1
        )
    }

    var schedule: AlarmSchedule {
        AlarmSchedule(
            id: Self.scheduleID,
            profileID: Fixture.profileID,
            name: self == .alpha ? "First" : "Second",
            kind: .sleep,
            bedtimeHour: 22,
            bedtimeMinute: 30,
            wakeHour: self == .alpha ? 6 : 7,
            wakeMinute: 30,
            weekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            wakeReminderLeadMinutes: 10,
            wakeAudio: .defaultBundled,
            isEnabled: true,
            sortOrder: 0,
            createdAt: Fixture.now,
            updatedAt: Fixture.now
        )
    }

    @discardableResult
    func activate(_ database: LocalDatabase) async throws -> LocalProfile {
        try await database.activateAuthenticatedProfile(
            userID: subject,
            provider: .google,
            sessionExpiresAt: Fixture.now.addingTimeInterval(3600),
            now: Fixture.now
        )
    }

    func seed(_ database: LocalDatabase, site: Auth3Site) async throws {
        var profile = Fixture.profile()
        profile.ownership = .accountLinked
        profile.accountUserID = subject
        profile.accountLinkState = .linked
        profile.displayName = self == .alpha ? "First" : "Second"
        profile.onboardingCompletedAt = self == .alpha ? nil : Fixture.now
        var settings = Fixture.settings(revision: self == .alpha ? 2 : 3)
        settings.bedtimeRemindersEnabled = self == .alpha
        settings.hapticsEnabled = self == .beta
        try await database.createProfile(profile, settings: settings)
        try await activate(database)
        try await seedQuestionnaire(database)
        _ = try await database.saveAlarmSchedule(schedule, profileID: Fixture.profileID)
        try await database.submitCheckIn(checkIn, draftID: nil)
        try await database.enqueue(Fixture.operation())
        try await database.savePersonalAudioClipMetadata(clip, authenticatedUserID: subject)
        try await database.setLocalRecoveryAudioDefault(
            .personalClip(Self.clipID),
            profileID: Fixture.profileID,
            authenticatedUserID: subject,
            updatedAt: Fixture.now
        )
        try marker.write(to: site.marker, options: .withoutOverwriting)
    }

    private func seedQuestionnaire(_ database: LocalDatabase) async throws {
        try await database.saveQuestionnaireDraft(QuestionnaireDraft(
            id: Fixture.uuid("72000000-0000-4000-8000-000000000004"),
            profileID: Fixture.profileID,
            accountUserID: subject,
            episodeFrequency: self == .alpha ? .monthly : .weekly,
            postEpisodeFeeling: self == .alpha ? nil : .awakeScared,
            calmingPersonContext: self == .alpha ? nil : .alone,
            createdAt: Fixture.now,
            updatedAt: Fixture.now
        ))
        if self == .beta {
            _ = try await database.completeQuestionnaireDraft(
                profileID: Fixture.profileID,
                authenticatedUserID: subject,
                calculatedAt: Fixture.now.addingTimeInterval(1)
            )
        }
    }
}
