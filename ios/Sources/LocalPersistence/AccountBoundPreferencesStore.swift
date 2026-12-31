import Foundation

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
