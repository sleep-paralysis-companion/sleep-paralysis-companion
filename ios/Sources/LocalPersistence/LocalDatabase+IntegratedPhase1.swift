import Foundation
import GRDB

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

extension LocalDatabase {
    /// Read-only sign-in entry hint derived strictly from the saved local
    /// profile and its account binding (AUTH-2). Never exposes an email,
    /// identifier, or profile content, and never reflects a rejected candidate.
    func savedAccountEntryHint() throws -> SavedAccountEntryHint {
        try pool.read { database in
            guard let profile = try LocalProfileRecord.order(Column("createdAt")).fetchOne(database) else {
                return .empty
            }
            let binding = try AccountBindingRecord.filter(Column("profileID") == profile.id).fetchOne(database)
            let provider = binding.flatMap { AuthenticationProvider(rawValue: $0.provider) }
            return SavedAccountEntryHint(hasSavedProfile: true, provider: provider)
        }
    }

    /// Read-only ownership probe for sign-in preparation (AUTH-1B): the
    /// account linked to the first local profile, if any. Performs no
    /// writes, so a rejected candidate creates no profile, queue work,
    /// or sync worker.
    func firstProfileAccountUserID() throws -> UUID? {
        try pool.read { database in
            let record = try LocalProfileRecord.order(Column("createdAt")).fetchOne(database)
            guard let raw = record?.accountUserID else { return nil }
            return UUID(uuidString: raw)
        }
    }

    /// Read-only profile lookup for post-activation recovery tests (AUTH-1B.2):
    /// the local profile ID owned by the given account, if any. Performs no
    /// writes.
    func profileID(forAccountUserID userID: UUID) throws -> UUID? {
        try pool.read { database in
            let record = try LocalProfileRecord.filter(Column("accountUserID") == userID.uuidString).fetchOne(database)
            guard let raw = record?.id else { return nil }
            return UUID(uuidString: raw)
        }
    }

    func activateAuthenticatedProfile(
        userID: UUID,
        provider: AuthenticationProvider,
        sessionExpiresAt: Date,
        now: Date,
        restoringProfileID: UUID? = nil
    ) throws -> LocalProfile {
        var result: LocalProfile?
        try write { database in
            let first = try LocalProfileRecord.order(Column("createdAt")).fetchOne(database)
            // Only explicit acceptance may create or link. The profile could have
            // changed while the SDK was refreshing the stored credentials.
            if let restoringProfileID {
                guard let first, first.id == restoringProfileID.uuidString,
                      first.accountUserID == userID.uuidString,
                      first.ownership == ProfileOwnership.accountLinked.rawValue,
                      first.accountLinkState == AccountLinkState.linked.rawValue
                else { throw AuthenticationError.wrongAccount }
            }
            if var existing = first {
                if let accountUserID = existing.accountUserID, accountUserID != userID.uuidString {
                    throw AuthenticationError.wrongAccount
                }
                existing.accountUserID = userID.uuidString
                existing.ownership = ProfileOwnership.accountLinked.rawValue
                existing.accountLinkState = AccountLinkState.linked.rawValue
                existing.productNoticeVersion = ProductNotice.currentVersion
                existing.productNoticeSeenAt = now.timeIntervalSince1970
                try existing.update(database)
                if try AppSettingsRecord.fetchOne(database, key: existing.id) == nil {
                    guard let profileID = UUID(uuidString: existing.id) else {
                        throw LocalDatabaseError.corruptOrUnreadable
                    }
                    try AppSettingsRecord(
                        AppSettings(
                            profileID: profileID,
                            preferredGroundingAssetID: nil,
                            preferredModality: .audio,
                            hapticsEnabled: true,
                            lastSelectedHistoryPeriod: .thirtyDays,
                            diagnosticsEnabled: false,
                            defaultSleepSupport: .quickSleep,
                            defaultPostEpisodeSupport: .calmingAudio,
                            updatedAt: now,
                            revision: 1
                        )
                    ).insert(database)
                }
                try AccountBindingRecord(
                    profileID: existing.id,
                    userID: userID.uuidString,
                    provider: provider.rawValue,
                    maskedIdentifier: nil,
                    linkedAt: now.timeIntervalSince1970,
                    sessionExpiresAt: sessionExpiresAt.timeIntervalSince1970,
                    requiresReauthentication: false
                ).save(database)
                result = try existing.domainValue()
                return
            }

            let profile = LocalProfile(
                id: UUID(),
                createdAt: now,
                onboardingCompletedAt: nil,
                productNoticeVersion: ProductNotice.currentVersion,
                productNoticeSeenAt: now,
                ownership: .accountLinked,
                accountUserID: userID,
                accountLinkState: .linked,
                displayName: nil,
                revision: 1
            )
            try LocalProfileRecord(profile).insert(database)
            try AppSettingsRecord(
                AppSettings(
                    profileID: profile.id,
                    preferredGroundingAssetID: nil,
                    preferredModality: .audio,
                    hapticsEnabled: true,
                    lastSelectedHistoryPeriod: .thirtyDays,
                    diagnosticsEnabled: false,
                    defaultSleepSupport: .quickSleep,
                    defaultPostEpisodeSupport: .calmingAudio,
                    updatedAt: now,
                    revision: 1
                )
            ).insert(database)
            try AccountBindingRecord(
                profileID: profile.id.uuidString,
                userID: userID.uuidString,
                provider: provider.rawValue,
                maskedIdentifier: nil,
                linkedAt: now.timeIntervalSince1970,
                sessionExpiresAt: sessionExpiresAt.timeIntervalSince1970,
                requiresReauthentication: false
            ).insert(database)
            result = profile
        }
        guard let result else { throw LocalDatabaseError.writeFailed }
        return result
    }

    func markIntegratedOnboardingComplete(
        profileID: UUID,
        userID: UUID,
        completedAt: Date
    ) throws {
        try write { database in
            guard var profile = try LocalProfileRecord.fetchOne(database, key: profileID.uuidString),
                  profile.accountUserID == userID.uuidString
            else {
                throw AuthenticationError.wrongAccount
            }
            if profile.onboardingCompletedAt == nil {
                profile.onboardingCompletedAt = completedAt.timeIntervalSince1970
                try profile.update(database)
            }
        }
    }

    func updateProfileDisplayName(
        _ displayName: String,
        profileID: UUID,
        userID: UUID
    ) throws -> LocalProfile {
        var updated: LocalProfile?
        try write { database in
            guard var record = try LocalProfileRecord.fetchOne(database, key: profileID.uuidString) else {
                throw LocalDatabaseError.corruptOrUnreadable
            }
            guard record.accountUserID == userID.uuidString else {
                throw AuthenticationError.wrongAccount
            }
            record.displayName = displayName
            record.revision += 1
            try record.update(database)
            updated = try record.domainValue()
        }
        guard let updated else { throw LocalDatabaseError.writeFailed }
        return updated
    }
}
