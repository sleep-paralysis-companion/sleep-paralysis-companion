import Foundation

extension LocalDatabase {
    func partnerContact(profileID: UUID) throws -> PartnerContact? {
        try pool.read { database in
            try PartnerContactRecord.fetchOne(database, key: profileID.uuidString)?.domainValue()
        }
    }

    func savePartnerCallPreferences(
        _ settings: AppSettings,
        contact: PartnerContact?,
        userID: UUID,
        operation: SynchronizationOperation
    ) throws {
        let profileID = settings.profileID
        try write { database in
            let profile = try LocalProfileRecord.fetchOne(database, key: profileID.uuidString)?.domainValue()
            guard profile?.accountUserID == userID else { throw AuthenticationError.wrongAccount }
            if let contact {
                try PartnerContactRecord(contact, profileID: profileID, updatedAt: settings.updatedAt).save(database)
            } else {
                try PartnerContactRecord.deleteOne(database, key: profileID.uuidString)
            }
            try AppSettingsRecord(settings).update(database)
            try enqueueLatestUpsert(operation, in: database)
        }
    }

    func savePartnerContact(
        _ contact: PartnerContact,
        profileID: UUID,
        authenticatedUserID: UUID
    ) throws {
        guard let profile = try profile(id: profileID),
              profile.accountUserID == authenticatedUserID
        else {
            throw AuthenticationError.wrongAccount
        }
        try write { database in
            try PartnerContactRecord(
                contact,
                profileID: profileID,
                updatedAt: Date()
            ).save(database)
        }
    }

    func deletePartnerContact(profileID: UUID, authenticatedUserID: UUID) throws {
        guard let profile = try profile(id: profileID),
              profile.accountUserID == authenticatedUserID
        else {
            throw AuthenticationError.wrongAccount
        }
        try write { database in
            try PartnerContactRecord.deleteOne(database, key: profileID.uuidString)
        }
    }
}
