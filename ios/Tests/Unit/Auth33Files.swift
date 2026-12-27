import CryptoKit
import Darwin
import Foundation

nonisolated enum Auth33Files {
    static func originals(_ root: URL, required: Bool) throws -> [String: Data]? {
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        let candidates = names.filter { UUID(uuidString: $0)?.uuidString == $0 }
        if !required, candidates.isEmpty {
            return nil
        }
        for name in names where name.hasPrefix("store") {
            _ = try Auth32Identity(root.appendingPathComponent(name))
        }
        let clips = try Auth33Database.clips(root)
        guard Set(candidates) == Set(clips.keys.map(\.uuidString)) else { throw Auth32Error.incomplete }
        var result: [String: Data] = [:]
        for (key, size) in clips {
            let url = root.appendingPathComponent(key.uuidString)
            let bytes = try Auth32Files.contents(url)
            try Auth32Files.check(url, as: Auth32Files.owner)
            guard bytes.count == size else { throw Auth32Error.corrupt }
            result[key.uuidString] = Data(SHA256.hash(data: bytes))
        }
        return result
    }

    static func flush(_ url: URL, directory: Bool = true) throws {
        let identity = try Auth32Identity(url, directory: directory)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (directory ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw Auth32Error.disk }
        defer { close(fd) }
        guard fsync(fd) == 0, try Auth32Identity(url, directory: directory) == identity else {
            throw Auth32Error.disk
        }
    }
}

extension Auth33Files {
    static func create(_ root: URL, policy: FileProtectionType = Auth32Files.owner) throws {
        guard mkdir(root.path, 0o700) == 0 else { throw Auth32Error.conflict }
        _ = try Auth32Identity(root, directory: true)
        try Auth32Files.protect(root, as: policy)
        try flush(root.deletingLastPathComponent())
    }

    static func put(_ url: URL, bytes: Data = Data()) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Auth32Error.disk }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let identity = try Auth32Identity(url)
        try Auth32Files.protect(url, as: Auth32Files.owner)
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        try handle.close()
        guard try Auth32Identity(url) == identity else { throw Auth32Error.unsafe }
        try Auth32Files.check(url, as: Auth32Files.owner)
    }

    struct WAL: Codable, Equatable, Sendable {
        let identity: Auth32Identity
        let digest: Data
    }

    /// A checkpoint may truncate or remove WAL. SHM is a disposable index.
    /// Only the authorized nonempty log may supply pages to the frozen read.
    static func wal(_ root: URL) throws -> WAL? {
        let url = root.appendingPathComponent("store-wal")
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        guard names.contains("store-wal") else { return nil }
        let identity = try Auth32Identity(url)
        let bytes = try Auth32Files.contents(url)
        guard !bytes.isEmpty else { return nil }
        return WAL(identity: identity, digest: Data(SHA256.hash(data: bytes)))
    }

    static func inventory(
        _ root: URL, originals: [String: Data], source: Bool = false
    ) throws -> [String: Auth32Identity] {
        _ = try Auth32Identity(root, directory: true)
        try Auth32Files.check(root, as: Auth32Files.owner)
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: root.path))
        let required = Set(["store", "marker", "store.settings-worker.lock"]).union(originals.keys)
        guard names == required || source && names == required.union(["store-wal", "store-shm"]) else {
            throw Auth32Error.incomplete
        }
        var result: [String: Auth32Identity] = [:]
        for name in names {
            let url = root.appendingPathComponent(name)
            let identity = try Auth32Identity(url)
            if required.contains(name) {
                try Auth32Files.check(url, as: Auth32Files.owner)
                result[name] = identity
            }
            if let digest = originals[name] {
                guard try Data(SHA256.hash(data: Auth32Files.contents(url))) == digest else {
                    throw Auth32Error.corrupt
                }
            }
        }
        guard try Auth32Files.contents(root.appendingPathComponent("store.settings-worker.lock")).isEmpty else {
            throw Auth32Error.unsafe
        }
        return result
    }

    static func budget(_ root: URL, available: UInt64? = nil) throws {
        let filesystem = try FileManager.default.attributesOfFileSystem(forPath: root.path)
        guard let free = (filesystem[.systemFreeSize] as? NSNumber)?.uint64Value else { throw Auth32Error.disk }
        var total: UInt64 = 8 * 1024 * 1024
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path) {
            let url = root.appendingPathComponent(name)
            _ = try Auth32Identity(url)
            guard let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber,
                  size.uint64Value <= (.max - total) / 6 else { throw Auth32Error.disk }
            total += size.uint64Value * 6
        }
        guard min(available ?? free, free) >= total else { throw Auth32Error.disk }
    }

    static func move(_ from: URL, _ to: URL, swap: Bool = false) throws {
        let identity = try Auth32Identity(from, directory: !swap)
        guard try Auth32Identity(to.deletingLastPathComponent(), directory: true).device == identity.device,
              renamex_np(from.path, to.path, UInt32(swap ? RENAME_SWAP : RENAME_EXCL)) == 0,
              try Auth32Identity(to, directory: !swap) == identity else { throw Auth32Error.conflict }
        try flush(from.deletingLastPathComponent())
        try flush(to.deletingLastPathComponent())
    }
}
