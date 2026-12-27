import Foundation
import XCTest

nonisolated enum Auth3Failure: Error {
    case location, integrity, fixture
}

nonisolated struct Auth3Site: Sendable {
    let root: URL
    private let identity: UInt64
    var url: URL {
        root.appendingPathComponent("store")
    }

    var marker: URL {
        root.appendingPathComponent("marker")
    }

    fileprivate init(in parent: URL) throws {
        root = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        identity = try Self.allocate(root)
    }

    fileprivate static func allocate(_ directory: URL) throws -> UInt64 {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        return try inode(directory)
    }

    fileprivate static func inode(_ directory: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let number = attributes[.systemFileNumber] as? NSNumber,
              directory.resolvingSymlinksInPath().path == directory.path
        else { throw Auth3Failure.location }
        return number.uint64Value
    }

    func requireExisting() throws {
        try validate(url)
        guard FileManager.default.fileExists(atPath: url.path) else { throw Auth3Failure.location }
    }

    func requireFresh() throws {
        try validate(url)
        guard try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty else {
            throw Auth3Failure.location
        }
    }

    func validate(_ candidate: URL?) throws {
        guard let candidate, candidate == url, candidate.isFileURL,
              try Self.inode(root) == identity else { throw Auth3Failure.location }
        for file in [
            url,
            marker,
            url.appendingPathExtension("settings-worker.lock"),
            URL(fileURLWithPath: url.path + "-journal"),
            URL(fileURLWithPath: url.path + "-wal"),
            URL(fileURLWithPath: url.path + "-shm"),
        ] {
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      (attributes[.referenceCount] as? NSNumber)?.intValue == 1
                else { throw Auth3Failure.location }
            } catch CocoaError.fileReadNoSuchFile {
                continue
            }
        }
    }
}

struct Auth3Space {
    let first: Auth3Site
    let second: Auth3Site
    let guest: Auth3Site
    let stage: Auth3Site

    init(_ test: XCTestCase) throws {
        let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let identity = try Auth3Site.allocate(parent)
        test.addTeardownBlock {
            guard try Auth3Site.inode(parent) == identity else { throw Auth3Failure.location }
            try FileManager.default.removeItem(at: parent)
        }
        first = try Auth3Site(in: parent)
        second = try Auth3Site(in: parent)
        guest = try Auth3Site(in: parent)
        stage = try Auth3Site(in: parent)
        for site in [first, second, guest, stage] {
            try site.requireFresh()
        }
    }
}
