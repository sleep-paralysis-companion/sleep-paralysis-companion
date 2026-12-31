import CryptoKit
import Foundation

nonisolated struct LocalStoreLocation: Sendable {
    private let namespace: String

    private(set) var accountFolder: String?

    init(namespace: String) {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        if !namespace.isEmpty,
           namespace.count <= 64,
           namespace.unicodeScalars.allSatisfy(allowed.contains)
        {
            self.namespace = namespace
        } else {
            self.namespace = "primary"
        }
    }

    /// Preserve the original database in place. No account identifier, email or
    /// credential is used as a path component. The selection cannot authorize access.
    func scoped(to userID: UUID) -> Self {
        var copy = self
        copy.accountFolder = SHA256.hash(data: Data(userID.uuidString.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return copy
    }

    private func selectionURL() throws -> URL {
        try databaseURL().deletingLastPathComponent().appendingPathComponent("active-store")
    }

    func selectedLocation() throws -> Self {
        let data: Data
        do {
            data = try Data(contentsOf: selectionURL())
        } catch CocoaError.fileReadNoSuchFile {
            return self
        }
        guard let name = String(data: data, encoding: .utf8) else {
            throw LocalDatabaseError.corruptOrUnreadable
        }
        if name == "primary" {
            return self
        }
        guard name.utf8.count == 64, name.allSatisfy(\.isHexDigit) else {
            throw LocalDatabaseError.corruptOrUnreadable
        }
        var copy = self
        copy.accountFolder = name
        guard try copy.databaseExists() else { throw LocalDatabaseError.corruptOrUnreadable }
        return copy
    }

    func databaseExists() throws -> Bool {
        do {
            return try databaseURL().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        } catch CocoaError.fileReadNoSuchFile {
            return false
        }
    }

    func select(_ location: Self) throws {
        try Data((location.accountFolder ?? "primary").utf8).write(
            to: selectionURL(),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }

    func databaseURL() throws -> URL {
        let manager = FileManager.default
        let applicationSupport = try manager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        var directory = applicationSupport
            .appendingPathComponent("SleepParalysisCompanion", isDirectory: true)
            .appendingPathComponent(namespace, isDirectory: true)
        if let accountFolder {
            directory.appendPathComponent(accountFolder, isDirectory: true)
        }
        try manager.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory.appendingPathComponent("local.sqlite", isDirectory: false)
    }
}
