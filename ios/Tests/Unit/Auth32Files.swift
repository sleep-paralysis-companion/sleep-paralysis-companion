import Darwin
import Foundation

nonisolated enum Auth32Error: Error, Equatable {
    case empty, missing, migration, version, corrupt, ownership, locked, transaction
    case unsafe, stale, conflict, incomplete, unknown, protection, disk, busy
}

nonisolated struct Auth32Identity: Codable, Hashable, Sendable {
    let device: Int32
    let inode: UInt64
    let born: Int
    let nanos: Int

    init(_ url: URL, directory: Bool = false) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw errno == ENOENT ? Auth32Error.missing : Auth32Error.locked
        }
        guard info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || info.st_nlink == 1,
              url.isFileURL, url.path == url.resolvingSymlinksInPath().path
        else { throw Auth32Error.unsafe }
        device = info.st_dev
        inode = info.st_ino
        born = info.st_birthtimespec.tv_sec
        nanos = info.st_birthtimespec.tv_nsec
    }
}

nonisolated enum Auth32Files {
    static let owner = FileProtectionType.completeUntilFirstUserAuthentication

    static func protect(_ url: URL, as policy: FileProtectionType) throws {
        var location = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try FileManager.default.setAttributes([.protectionKey: policy], ofItemAtPath: url.path)
            try location.setResourceValues(values)
            #if targetEnvironment(simulator)
                // Simulator accepts setAttributes but omits protectionKey on readback.
                // Persist the requested class separately for fault and replacement tests only.
                let bytes = Data(policy.rawValue.utf8)
                let result = bytes.withUnsafeBytes {
                    setxattr(url.path, "app.spc.synthetic.protection", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
                }
                guard result == 0 else { throw Auth32Error.protection }
            #endif
            try check(url, as: policy)
        } catch {
            throw Auth32Error.protection
        }
    }

    static func check(_ url: URL, as policy: FileProtectionType) throws {
        let fresh = URL(fileURLWithPath: url.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: fresh.path)
        var matches = attributes[.protectionKey] as? FileProtectionType == policy
        #if targetEnvironment(simulator)
            if attributes[.protectionKey] == nil {
                var buffer = Data(count: 128)
                let size = buffer.withUnsafeMutableBytes {
                    getxattr(url.path, "app.spc.synthetic.protection", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
                }
                matches = size > 0 && buffer.prefix(size) == Data(policy.rawValue.utf8)
            }
        #endif
        guard matches,
              try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        else { throw Auth32Error.protection }
    }

    static func contents(_ url: URL) throws -> Data {
        let identity = try Auth32Identity(url)
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw Auth32Error.locked }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_ino == identity.inode, info.st_dev == identity.device,
              info.st_size <= 1_048_576 else { throw Auth32Error.unsafe }
        let bytes = try handle.readToEnd() ?? Data()
        try handle.close()
        return bytes
    }

    /// Empty inode first. Never put sensitive data into an unprotected staging file.
    static func replace(
        _ target: URL,
        policy: FileProtectionType,
        fault: Auth32Error? = nil,
        payload: (Auth32Identity) throws -> Data,
        commit: () throws -> Void
    ) throws {
        let parent = target.deletingLastPathComponent()
        let directory = try Auth32Identity(parent, directory: true)
        let temporary = parent.appendingPathComponent(UUID().uuidString)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Auth32Error.disk }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let identity = try Auth32Identity(temporary)
        defer {
            if (try? Auth32Identity(parent, directory: true)) == directory,
               (try? Auth32Identity(temporary)) == identity
            {
                unlink(temporary.path)
            }
        }
        if fault == .protection {
            throw Auth32Error.protection
        }
        try protect(temporary, as: policy)
        if fault == .disk {
            throw Auth32Error.disk
        }
        try handle.write(contentsOf: payload(identity))
        try handle.synchronize()
        try handle.close()
        try check(temporary, as: policy)
        if fault == .transaction {
            throw Auth32Error.transaction
        }
        try commit()
        guard try Auth32Identity(parent, directory: true) == directory,
              try Auth32Identity(temporary) == identity,
              rename(temporary.path, target.path) == 0 else { throw Auth32Error.transaction }
        guard try Auth32Identity(target) == identity else { throw Auth32Error.unsafe }
        try check(target, as: policy)
    }
}
