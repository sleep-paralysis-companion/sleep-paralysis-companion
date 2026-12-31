import Foundation

nonisolated enum AppTab: String, CaseIterable, Codable, Hashable, Sendable {
    case sleep
    case journal
    case home
    case activity
    case me

    static let allCases: [AppTab] = [.sleep, .home, .me]
    static let activeCases: [AppTab] = [.sleep, .home, .me]

    init(from decoder: any Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case "history", "journal":
            self = .sleep
        case "report", "activity":
            self = .home
        case "settings":
            self = .me
        default:
            guard let value = Self(rawValue: rawValue) else {
                throw try DecodingError.dataCorruptedError(
                    in: decoder.singleValueContainer(),
                    debugDescription: "Unknown app tab: \(rawValue)"
                )
            }
            self = value
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

nonisolated enum AppRoute: String, CaseIterable, Codable, Hashable, Sendable {
    case audioLibrary
    case audioPlayer
    case curatedAudioLibrary
    case sleepSchedule
    case alarmHistory
    case alarmScheduleEditor
    case morningCheckIn
    case checkInHistory
    case checkInDetail
    case editQuestionnaire
    case accessibility
    case dataPrivacy
    case helpLegal
    case account
    case editProfile
    case defaultSettings
}

nonisolated enum AppSheet: String, Codable, Hashable, Identifiable, Sendable {
    case audioImport
    case structuredExport

    var id: String {
        rawValue
    }
}

nonisolated enum LaunchDestination: Equatable, Sendable {
    case loading
    case splash
    case introduction(Int)
    case authentication
    case question(QuestionnaireQuestion)
    case recommendedSetup
    case personalAudio
    case sleepSchedule
    case chooseYourPlan
    case home
    case recoverableError
}

nonisolated enum AccountAccessState: Equatable, Sendable {
    case signedOut
    case signedInMatching
    case wrongAccount
    case authenticationRequired
    case expired
}

/// Retained only so superseded source/evidence fixtures remain buildable.
nonisolated enum ProductNoticePresentation: Equatable, Sendable {
    case initial
    case updated
}

nonisolated struct RouteRestorationEnvelope: Codable, Equatable, Sendable {
    static let currentVersion = 2

    let generation: UUID?
    let version: Int
    let profileID: UUID
    let selectedTab: AppTab
    let path: [AppRoute]
    let sheet: AppSheet?

    init(profileID: UUID, selectedTab: AppTab, path: [AppRoute], sheet: AppSheet?, generation: UUID? = nil) {
        self.generation = generation
        version = Self.currentVersion
        self.profileID = profileID
        self.selectedTab = selectedTab
        self.path = path
        self.sheet = sheet
    }
}

nonisolated struct RouteRestorationCodec: Sendable {
    func encode(_ envelope: RouteRestorationEnvelope) -> String? {
        try? JSONEncoder().encode(envelope).base64EncodedString()
    }

    func decode(_ value: String, profileID: UUID) -> RouteRestorationEnvelope? {
        guard let data = Data(base64Encoded: value),
              let envelope = try? JSONDecoder().decode(RouteRestorationEnvelope.self, from: data),
              envelope.version == RouteRestorationEnvelope.currentVersion,
              envelope.profileID == profileID
        else {
            return nil
        }
        return envelope
    }
}

nonisolated struct DeepLinkResolver: Sendable {
    private static let hostRoutes: [String: AppRoute] = [
        "audio": .audioLibrary,
        "player": .audioPlayer,
        "audio-player": .audioPlayer,
        "catalog": .curatedAudioLibrary,
        "curated-audio": .curatedAudioLibrary,
        "schedule": .alarmHistory,
        "schedules": .alarmHistory,
        "alarm-history": .alarmHistory,
        "checkin": .morningCheckIn,
        "history": .checkInHistory,
        "checkin-history": .checkInHistory,
        "privacy": .dataPrivacy,
        "help": .helpLegal,
        "account": .account,
    ]

    func route(for url: URL) -> AppRoute? {
        guard url.scheme?.lowercased() == "spc",
              let host = url.host?.lowercased()
        else {
            return nil
        }
        return Self.hostRoutes[host]
    }
}
