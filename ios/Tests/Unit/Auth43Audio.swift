import CryptoKit
import Foundation
@testable import SleepParalysisCompanion

/// Disposable injected audio effects. This is not a production audio service.
@MainActor
final class Auth43Audio {
    enum Failure: Error { case denied, missing, recording, invalid }
    struct Handle: Hashable {
        fileprivate let id: UUID
        fileprivate let owner: Auth42Owner
    }

    private struct Store: Hashable {
        let root: UUID
        let generation: UInt64
        init(_ owner: Auth42Owner) {
            root = owner.root; generation = owner.store
        }
    }

    private struct File {
        let url: URL
        let identity: Auth32Identity
        let digest: SHA256.Digest
    }

    private struct Contents {
        var clips: [UUID: File] = [:]
        var prepared: [UUID: File] = [:]
        var catalog: [String: File] = [:]
        var artwork: [String: File] = [:]
        var exports: [UUID: (file: File, clip: UUID)] = [:]
        var selected: UUID?
    }

    private struct Delivery {
        let handle: Handle
        let file: File
        let export: Bool
        let clipID: UUID?
    }

    private let directory: URL
    private var directoryIdentity: Auth32Identity?
    private var ownedFiles: [URL: Auth32Identity] = [:]
    private var stores: [Store: Contents] = [:]
    private var current: Auth42Owner?
    private var latest: [Store: Auth42Owner] = [:]
    private var sealed = Set<Auth42Owner>()
    private var retired = Set<Auth42Owner>()
    private var deliveries: [UUID: Delivery] = [:]
    private var recording: Auth42Owner?
    private var player: Handle?

    init() {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
            UUID().uuidString,
            isDirectory: true
        )
    }

    isolated deinit {
        guard let directoryIdentity,
              (try? Auth32Identity(directory, directory: true)) == directoryIdentity else { return }
        for (url, identity) in ownedFiles where (try? Auth32Identity(url)) == identity {
            try? FileManager.default.removeItem(at: url)
        }
        // Removing only an empty directory avoids recursive deletion of unknown entries.
        if (try? FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty) == true {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func activate(_ owner: Auth42Owner) {
        guard current == nil, !sealed.contains(owner), !retired.contains(owner) else { return }
        current = owner
        latest[Store(owner)] = owner
    }

    func seal(_ owner: Auth42Owner) {
        sealed.insert(owner)
    }

    func retire(_ owner: Auth42Owner) throws {
        if retired.contains(owner) {
            return
        }
        guard current == owner, sealed.contains(owner) else { throw Failure.denied }
        inactive(owner)
        let key = Store(owner)
        if var contents = stores[key] {
            for entry in contents.exports.values {
                try remove(entry.file)
            }
            contents.exports.removeAll()
            stores[key] = contents
        }
        deliveries = deliveries.filter { $0.value.handle.owner != owner }
        retired.insert(owner)
        current = nil
    }

    func inactive(_ owner: Auth42Owner) {
        guard current == owner else { return }
        recording = nil
        player = nil
        deliveries = deliveries.filter { $0.value.handle.owner != owner }
    }

    func purge(_ owner: Auth42Owner) throws {
        let key = Store(owner)
        guard let contents = stores[key] else { return }
        guard retired.contains(owner), latest[key] == owner, current == nil || current == owner else {
            throw Failure.denied
        }
        for file in Array(contents.clips.values) + Array(contents.prepared.values)
            + Array(contents.catalog.values) + Array(contents.artwork.values) + contents.exports.values.map(\.file)
        {
            try remove(file)
        }
        stores[key] = nil
    }

    private func require(_ owner: Auth42Owner) throws {
        guard current == owner, !sealed.contains(owner), !retired.contains(owner) else { throw Failure.denied }
    }

    private func checkDirectory() throws {
        guard let directoryIdentity,
              try Auth32Identity(directory, directory: true) == directoryIdentity else { throw Failure.invalid }
        try Auth32Files.check(directory, as: Auth32Files.owner)
    }

    private func write(_ bytes: Data) throws -> File {
        guard !bytes.isEmpty else { throw Failure.invalid }
        if directoryIdentity == nil {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try Auth32Files.protect(directory, as: Auth32Files.owner)
            directoryIdentity = try Auth32Identity(directory, directory: true)
        }
        try checkDirectory()
        let url = directory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw Failure.invalid }
        try Auth32Files.protect(url, as: Auth32Files.owner)
        let identity = try Auth32Identity(url)
        ownedFiles[url] = identity
        let output = try FileHandle(forWritingTo: url)
        try output.write(contentsOf: bytes)
        try output.close()
        let file = File(url: url, identity: identity, digest: SHA256.hash(data: bytes))
        _ = try read(file)
        return file
    }

    private func read(_ file: File) throws -> Data {
        try checkDirectory()
        guard try Auth32Identity(file.url) == file.identity else { throw Failure.invalid }
        try Auth32Files.check(file.url, as: Auth32Files.owner)
        let bytes = try Auth32Files.contents(file.url)
        guard SHA256.hash(data: bytes) == file.digest else { throw Failure.invalid }
        return bytes
    }

    private func remove(_ file: File) throws {
        try checkDirectory()
        guard try Auth32Identity(file.url) == file.identity else { throw Failure.invalid }
        try FileManager.default.removeItem(at: file.url)
        ownedFiles[file.url] = nil
    }

    func importClip(_ bytes: Data, id: UUID, owner: Auth42Owner) throws {
        try require(owner)
        let key = Store(owner)
        guard stores[key]?.clips[id] == nil else { throw Failure.invalid }
        let url = try write(bytes)
        var contents = stores[key] ?? Contents()
        contents.clips[id] = url
        stores[key] = contents
    }

    func startRecording(owner: Auth42Owner, permissionGranted: Bool, visibleAction: Bool) throws {
        try require(owner)
        guard permissionGranted, visibleAction, recording == nil else { throw Failure.denied }
        recording = owner
    }

    func stopRecording(_ bytes: Data, id: UUID, owner: Auth42Owner) throws {
        try require(owner)
        guard recording == owner else { throw Failure.recording }
        recording = nil
        try importClip(bytes, id: id, owner: owner)
    }

    func cancelRecording(owner: Auth42Owner) {
        if recording == owner {
            recording = nil
        }
    }

    func selectDefault(_ id: UUID, owner: Auth42Owner) throws {
        try require(owner)
        guard stores[Store(owner)]?.clips[id] != nil else { throw Failure.missing }
        stores[Store(owner)]?.selected = id
    }

    func deleteClip(_ id: UUID, owner: Auth42Owner) throws {
        try require(owner)
        let key = Store(owner)
        guard var contents = stores[key], let url = contents.clips[id] else { throw Failure.missing }
        var removals = [url]
        if let prepared = contents.prepared[id] {
            removals.append(prepared)
        }
        let matching = contents.exports.filter { $0.value.clip == id }
        for (handleID, entry) in matching {
            removals.append(entry.file)
            contents.exports[handleID] = nil
            deliveries[handleID] = nil
        }
        for file in removals {
            try remove(file)
        }
        contents.clips[id] = nil
        contents.prepared[id] = nil
        if contents.selected == id {
            contents.selected = nil
        }
        stores[key] = contents
        stopPlayback(owner: owner)
    }

    private func handle(_ file: File, owner: Auth42Owner, export: Bool, clipID: UUID? = nil) -> Handle {
        let handle = Handle(id: UUID(), owner: owner)
        deliveries[handle.id] = Delivery(handle: handle, file: file, export: export, clipID: clipID)
        return handle
    }

    func prepareExport(_ id: UUID, owner: Auth42Owner) throws -> Handle {
        try require(owner)
        let key = Store(owner)
        guard let source = stores[key]?.clips[id] else { throw Failure.missing }
        let copy = try write(read(source))
        let result = handle(copy, owner: owner, export: true, clipID: id)
        stores[key]?.exports[result.id] = (copy, id)
        return result
    }

    func cleanupExport(_ handle: Handle, owner: Auth42Owner) throws {
        try require(owner)
        guard handle.owner == owner, let item = deliveries[handle.id], item.export else { throw Failure.denied }
        try remove(item.file)
        deliveries[handle.id] = nil
        stores[Store(owner)]?.exports[handle.id] = nil
    }

    func play(_ id: UUID, owner: Auth42Owner) throws -> Handle {
        try require(owner)
        guard let url = stores[Store(owner)]?.clips[id] else { throw Failure.missing }
        _ = try read(url)
        stopPlayback(owner: owner)
        let result = handle(url, owner: owner, export: false)
        player = result
        return result
    }

    func stopPlayback(owner: Auth42Owner) {
        guard player?.owner == owner else { return }
        if let player {
            deliveries[player.id] = nil
        }
        player = nil
    }

    func download(_ bytes: Data, id: String, owner: Auth42Owner) throws {
        try require(owner)
        let key = Store(owner)
        guard stores[key]?.catalog[id] == nil else { throw Failure.invalid }
        let url = try write(bytes)
        var contents = stores[key] ?? Contents()
        contents.catalog[id] = url
        stores[key] = contents
    }

    func prepare(_ id: UUID, owner: Auth42Owner) throws {
        try require(owner)
        let key = Store(owner)
        guard let source = stores[key]?.clips[id], stores[key]?.prepared[id] == nil else { throw Failure.missing }
        let file = try write(read(source))
        stores[key]?.prepared[id] = file
    }

    func preparedBytes(_ id: UUID, owner: Auth42Owner) throws -> Data {
        try require(owner)
        guard let file = stores[Store(owner)]?.prepared[id] else { throw Failure.missing }
        return try read(file)
    }

    func saveArtwork(_ bytes: Data, id: String, owner: Auth42Owner) throws {
        try require(owner)
        let key = Store(owner)
        guard stores[key]?.artwork[id] == nil else { throw Failure.invalid }
        let file = try write(bytes)
        var contents = stores[key] ?? Contents()
        contents.artwork[id] = file
        stores[key] = contents
    }

    func artworkBytes(_ id: String, owner: Auth42Owner) throws -> Data {
        try require(owner)
        guard let file = stores[Store(owner)]?.artwork[id] else { throw Failure.missing }
        return try read(file)
    }

    /// Fault injection is restricted to files created by this fixture.
    func corruptClipForTest(_ id: UUID, owner: Auth42Owner, bytes: Data) throws {
        try require(owner)
        guard let file = stores[Store(owner)]?.clips[id] else { throw Failure.missing }
        _ = try read(file)
        let output = try FileHandle(forWritingTo: file.url)
        try output.seek(toOffset: 0)
        try output.write(contentsOf: bytes)
        try output.close()
    }

    func playCatalog(_ id: String, owner: Auth42Owner) throws -> Handle {
        try require(owner)
        guard let url = stores[Store(owner)]?.catalog[id] else { throw Failure.missing }
        _ = try read(url)
        stopPlayback(owner: owner)
        let result = handle(url, owner: owner, export: false)
        player = result
        return result
    }

    func deliver(_ handle: Handle, owner: Auth42Owner) -> Data? {
        guard (try? require(owner)) != nil, handle.owner == owner,
              let item = deliveries[handle.id], item.handle == handle else { return nil }
        return try? read(item.file)
    }
}
