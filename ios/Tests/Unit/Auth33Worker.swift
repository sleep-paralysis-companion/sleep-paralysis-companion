import Darwin
import Foundation

/// Existing-only synthetic worker exclusion. Never creates or repairs the lock inode.
final nonisolated class Auth33Worker {
    private let directory: URL
    private let directoryIdentity: Auth32Identity
    private let path: URL
    private let identity: Auth32Identity
    private let descriptor: Int32

    init(parent: URL, source: UUID) throws {
        directory = parent.appendingPathComponent(source.uuidString)
        directoryIdentity = try Auth32Identity(directory, directory: true)
        path = directory.appendingPathComponent("store.settings-worker.lock")
        identity = try Auth32Identity(path)
        let handle = open(path.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard handle >= 0 else { throw Auth32Error.locked }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            close(handle)
            throw Auth32Error.busy
        }
        descriptor = handle
        do {
            try validate()
        } catch {
            close(handle)
            throw error
        }
    }

    deinit { close(descriptor) }

    func validate() throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_dev == identity.device, info.st_ino == identity.inode,
              try Auth32Identity(directory, directory: true) == directoryIdentity,
              try Auth32Identity(path) == identity else { throw Auth32Error.unsafe }
    }
}
