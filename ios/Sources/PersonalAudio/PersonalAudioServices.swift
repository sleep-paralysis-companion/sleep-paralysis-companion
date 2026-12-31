import AVFoundation
import CoreMedia
import Foundation
import UniformTypeIdentifiers

nonisolated enum PersonalAudioDurationValidator {
    static func milliseconds(from duration: CMTime) throws -> Int64 {
        guard duration.isValid,
              duration.isNumeric,
              !duration.isIndefinite
        else {
            throw PersonaAudioValidationError.invalidAudioMetadata
        }
        let seconds = duration.seconds
        guard seconds.isFinite,
              seconds >= 0,
              seconds * 1000 <= Double(PersonalAudioPolicy.maximumDurationMilliseconds)
        else {
            throw PersonaAudioValidationError.invalidAudioMetadata
        }
        return Int64((seconds * 1000).rounded(.towardZero))
    }

    static func milliseconds(from seconds: TimeInterval) throws -> Int64 {
        guard seconds.isFinite,
              seconds >= 0,
              seconds * 1000 <= Double(PersonalAudioPolicy.maximumDurationMilliseconds)
        else {
            throw PersonaAudioValidationError.invalidAudioMetadata
        }
        return Int64((seconds * 1000).rounded(.towardZero))
    }
}

nonisolated enum RecordingLifecycleBoundary {
    static func requiresCancellation(isRecording: Bool, sceneIsActive: Bool) -> Bool {
        isRecording && !sceneIsActive
    }
}

nonisolated struct PersonalAudioDeletionToken: Sendable {
    let originalURL: URL
    let quarantinedURL: URL?
}

@MainActor
enum PersonalAudioLifecycleCoordinator {
    static func persistImported(
        persistMetadata: () async throws -> Void,
        removeCommittedBytes: () async throws -> Void
    ) async throws {
        do {
            try await persistMetadata()
        } catch {
            do {
                try await removeCommittedBytes()
            } catch {
                throw Phase1ActionError.audioUnavailable
            }
            throw error
        }
    }

    static func delete(
        stageBytes: () async throws -> PersonalAudioDeletionToken,
        deleteMetadata: () async throws -> Void,
        restoreMetadata: () async throws -> Void,
        commitBytes: (PersonalAudioDeletionToken) async throws -> Void,
        rollbackBytes: (PersonalAudioDeletionToken) async throws -> Void
    ) async throws {
        let token = try await stageBytes()
        do {
            try await deleteMetadata()
        } catch {
            try await rollbackBytes(token)
            throw error
        }
        do {
            try await commitBytes(token)
        } catch {
            try await restoreMetadata()
            try await rollbackBytes(token)
            throw error
        }
    }
}

nonisolated enum PersonalAudioImportError: Error, Equatable {
    case unsupportedFormat
    case unreadableSource
    case invalidAudio
    case tooLong
    case tooLarge
    case copyFailed

    static var supportedTypes: [UTType] {
        PersonalAudioStorageFormat.allCases.compactMap { UTType(filenameExtension: $0.rawValue) }
    }

    static func message(for error: Error) -> String {
        if error as? PersonaAudioValidationError == .maximumPersonalAudioClipsReached {
            return "You can keep up to 10 clips. Remove a clip before importing another."
        }
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace {
            return "There isn’t enough space on this iPhone. Free up space and try again."
        }
        switch error as? Self {
        case .unsupportedFormat:
            return "Choose an M4A, MP3, WAV, AIFF or CAF audio file."
        case .unreadableSource:
            return "This file couldn’t be opened. Download it in Files, then choose it again."
        case .invalidAudio:
            return "This clip couldn’t be played. Choose a different audio file."
        case .tooLong:
            return "Choose a clip up to 3 minutes long."
        case .tooLarge:
            return "Choose an audio file up to 25 MB."
        case .copyFailed, nil:
            return "The clip couldn’t be saved on this iPhone. Please try again."
        }
    }
}

actor PersonalAudioFileStore {
    private let protection: any ProtectedFileApplying

    init(protection: any ProtectedFileApplying = SystemProtectedFileApplicator()) {
        self.protection = protection
    }

    func importClip(
        from sourceURL: URL,
        profileID: UUID,
        clipID: UUID
    ) async throws -> PersonalAudioClipMetadata {
        let format = try Self.format(for: sourceURL)
        let destination = try clipURL(profileID: profileID, clipID: clipID, format: format)
        let directory = destination.deletingLastPathComponent()
        try protection.applyProtection(to: directory, kind: .personalAudio)
        // Keep the format hint for AVFoundation, never the user-selected filename.
        let temporary = directory.appendingPathComponent("\(UUID().uuidString).\(format.rawValue)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let byteCount = try await Self.coordinatedCopy(from: sourceURL, to: temporary)
        try Task.checkCancellation()
        try protection.applyProtection(to: temporary, kind: .personalAudio)
        let milliseconds = try Self.validateAudio(at: temporary)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporary, to: destination)
        return PersonalAudioClipMetadata(
            id: clipID,
            profileID: profileID,
            source: .imported,
            storageFormat: format,
            byteCount: byteCount,
            durationMilliseconds: milliseconds,
            createdOrImportedAt: Date(),
            availability: .ready,
            protectionVersion: 1
        )
    }

    /// File providers may need to download a selected item. Keep coordination off the main
    /// actor and the Swift concurrency pool, holding the picker grant through the entire read.
    private nonisolated static func coordinatedCopy(from source: URL, to temporary: URL) async throws -> Int64 {
        guard source.isFileURL else { throw PersonalAudioImportError.unreadableSource }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let scoped = source.startAccessingSecurityScopedResource()
                defer {
                    if scoped {
                        source.stopAccessingSecurityScopedResource()
                    }
                }
                var coordinationError: NSError?
                var result: Result<Int64, Error> = .failure(PersonalAudioImportError.unreadableSource)
                NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { file in
                    result = Result { try copyFile(from: file, to: temporary) }
                }
                continuation.resume(with: result)
            }
        }
    }

    private nonisolated static func copyFile(from source: URL, to temporary: URL) throws -> Int64 {
        let manager = FileManager.default
        // A provider can replace the contents at the very same URL. Read current attributes
        // under file coordination instead of reusing the picker's cached resource values.
        guard let attributes = try? manager.attributesOfItem(atPath: source.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? Int64
        else {
            throw PersonalAudioImportError.unreadableSource
        }
        guard size > 0 else { throw PersonalAudioImportError.invalidAudio }
        guard size <= PersonalAudioPolicy.maximumByteCount else { throw PersonalAudioImportError.tooLarge }
        guard let input = try? FileHandle(forReadingFrom: source) else {
            throw PersonalAudioImportError.unreadableSource
        }
        defer { try? input.close() }
        // Create our own protected file to avoid inheriting read-only provider metadata.
        try Data().write(
            to: temporary,
            options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication]
        )
        let output = try FileHandle(forWritingTo: temporary)
        defer { try? output.close() }
        var copied: Int64 = 0
        while let chunk = try input.read(upToCount: 65536), !chunk.isEmpty {
            copied += Int64(chunk.count)
            guard copied <= PersonalAudioPolicy.maximumByteCount else { throw PersonalAudioImportError.tooLarge }
            try output.write(contentsOf: chunk)
        }
        try output.synchronize()
        guard copied == size, try manager.attributesOfItem(atPath: temporary.path)[.size] as? Int64 == copied else {
            throw PersonalAudioImportError.copyFailed
        }
        return copied
    }

    private nonisolated static func validateAudio(at url: URL) throws -> Int64 {
        guard let audio = try? AVAudioFile(forReading: url),
              audio.length > 0, audio.processingFormat.sampleRate > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 1024)
        else { throw PersonalAudioImportError.invalidAudio }
        let duration = Double(audio.length) / audio.processingFormat.sampleRate
        guard let milliseconds = try? PersonalAudioDurationValidator.milliseconds(from: duration) else {
            throw PersonalAudioImportError.tooLong
        }
        do {
            try audio.read(into: buffer)
            guard buffer.frameLength > 0 else { throw PersonalAudioImportError.invalidAudio }
        } catch {
            throw PersonalAudioImportError.invalidAudio
        }
        return milliseconds
    }

    func recordingURL(profileID: UUID, clipID: UUID) throws -> URL {
        let url = try clipURL(profileID: profileID, clipID: clipID, format: .m4a)
        try protection.applyProtection(to: url.deletingLastPathComponent(), kind: .personalAudio)
        return url
    }

    func metadataForRecording(
        profileID: UUID,
        clipID: UUID,
        duration: TimeInterval
    ) throws -> PersonalAudioClipMetadata {
        let url = try clipURL(profileID: profileID, clipID: clipID, format: .m4a)
        let byteCount = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let milliseconds = try PersonalAudioDurationValidator.milliseconds(from: duration)
        guard PersonalAudioPolicy.validates(
            source: .recorded,
            storageFormat: .m4a,
            byteCount: Int64(byteCount),
            durationMilliseconds: milliseconds
        ) else {
            throw PersonaAudioValidationError.invalidAudioMetadata
        }
        try protection.applyProtection(to: url, kind: .personalAudio)
        return PersonalAudioClipMetadata(
            id: clipID,
            profileID: profileID,
            source: .recorded,
            storageFormat: .m4a,
            byteCount: Int64(byteCount),
            durationMilliseconds: milliseconds,
            createdOrImportedAt: Date(),
            availability: .ready,
            protectionVersion: 1
        )
    }

    func discardRecording(profileID: UUID, clipID: UUID) {
        guard let url = try? clipURL(profileID: profileID, clipID: clipID, format: .m4a) else {
            return
        }
        try? FileManager.default.removeItem(at: url)
    }

    func existingURL(for metadata: PersonalAudioClipMetadata) throws -> URL {
        let url = try clipURL(
            profileID: metadata.profileID,
            clipID: metadata.id,
            format: metadata.storageFormat
        )
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw Phase1ActionError.audioUnavailable
        }
        return url
    }

    func delete(_ metadata: PersonalAudioClipMetadata) throws {
        let token = try stageDeletion(metadata)
        try commitDeletion(token)
    }

    func stageDeletion(_ metadata: PersonalAudioClipMetadata) throws -> PersonalAudioDeletionToken {
        let url = try clipURL(
            profileID: metadata.profileID,
            clipID: metadata.id,
            format: metadata.storageFormat
        )
        guard FileManager.default.fileExists(atPath: url.path) else {
            return PersonalAudioDeletionToken(originalURL: url, quarantinedURL: nil)
        }
        let quarantineDirectory = url.deletingLastPathComponent()
            .appendingPathComponent(".PendingDeletion", isDirectory: true)
        try FileManager.default.createDirectory(
            at: quarantineDirectory,
            withIntermediateDirectories: true
        )
        try protection.applyProtection(to: quarantineDirectory, kind: .personalAudio)
        let quarantinedURL = quarantineDirectory.appendingPathComponent(
            "\(UUID().uuidString).\(metadata.storageFormat.rawValue)"
        )
        try FileManager.default.moveItem(at: url, to: quarantinedURL)
        return PersonalAudioDeletionToken(originalURL: url, quarantinedURL: quarantinedURL)
    }

    func commitDeletion(_ token: PersonalAudioDeletionToken) throws {
        guard let quarantinedURL = token.quarantinedURL else { return }
        try FileManager.default.removeItem(at: quarantinedURL)
    }

    func rollbackDeletion(_ token: PersonalAudioDeletionToken) throws {
        guard let quarantinedURL = token.quarantinedURL,
              FileManager.default.fileExists(atPath: quarantinedURL.path)
        else { return }
        try FileManager.default.moveItem(at: quarantinedURL, to: token.originalURL)
    }

    func deleteAll(profileID: UUID) throws {
        let directory = try directoryURL(profileID: profileID)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        try cleanupTemporaryExports()
    }

    func protectedExportURL(for metadata: PersonalAudioClipMetadata) throws -> URL {
        let source = try existingURL(for: metadata)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SleepParalysisCompanionAudioExports", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try protection.applyProtection(to: directory, kind: .sensitiveTemporaryExport)
        let url = directory.appendingPathComponent(
            "\(UUID().uuidString).\(metadata.storageFormat.rawValue)",
            isDirectory: false
        )
        try FileManager.default.copyItem(at: source, to: url)
        try protection.applyProtection(to: url, kind: .sensitiveTemporaryExport)
        return url
    }

    func removeTemporaryExport(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private func cleanupTemporaryExports() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SleepParalysisCompanionAudioExports", isDirectory: true)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func directoryURL(profileID: UUID) throws -> URL {
        let root = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = root
            .appendingPathComponent("SleepParalysisCompanion", isDirectory: true)
            .appendingPathComponent("PersonalAudio", isDirectory: true)
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func clipURL(
        profileID: UUID,
        clipID: UUID,
        format: PersonalAudioStorageFormat
    ) throws -> URL {
        try directoryURL(profileID: profileID)
            .appendingPathComponent("\(clipID.uuidString).\(format.rawValue)", isDirectory: false)
    }

    private nonisolated static func format(for url: URL) throws -> PersonalAudioStorageFormat {
        switch url.pathExtension.lowercased() {
        case "m4a": .m4a
        case "mp3": .mp3
        case "wav": .wav
        case "aif", "aiff": .aiff
        case "caf": .caf
        default: throw PersonalAudioImportError.unsupportedFormat
        }
    }
}

@MainActor
final class RecoveryAudioController: NSObject, AVAudioPlayerDelegate, AVAudioRecorderDelegate {
    static let maximumRecordingDuration: TimeInterval = 180

    private(set) var playbackState = GroundingPlaybackState.idle
    private(set) var isRecording = false
    private(set) var recordingDuration: TimeInterval = 0

    private var player: AVAudioPlayer?
    private var recorder: AVAudioRecorder?
    private var recordingStartedAt: Date?
    private var interruptionTask: Task<Void, Never>?
    var recordingEndedUnexpectedly: (@MainActor @Sendable () -> Void)?
    var playbackStateDidChange: (@MainActor @Sendable (GroundingPlaybackState) -> Void)?

    override init() {
        super.init()
        interruptionTask = Task { @MainActor [weak self] in
            for await notification in NotificationCenter.default.notifications(
                named: AVAudioSession.interruptionNotification
            ) {
                guard let self,
                      isRecording,
                      let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: rawType) == .began
                else { continue }
                cancelRecording()
                recordingEndedUnexpectedly?()
            }
        }
    }

    func microphonePermission() -> AVAudioApplication.recordPermission {
        AVAudioApplication.shared.recordPermission
    }

    func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { allowed in
                continuation.resume(returning: allowed)
            }
        }
    }

    func startRecording(to url: URL) throws {
        guard !isRecording else { throw Phase1ActionError.audioUnavailable }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker])
            try session.setActive(true)
            let recorder = try AVAudioRecorder(
                url: url,
                settings: [
                    AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                    AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
                ]
            )
            recorder.delegate = self
            guard recorder.record(forDuration: Self.maximumRecordingDuration) else {
                recorder.deleteRecording()
                throw Phase1ActionError.audioUnavailable
            }
            self.recorder = recorder
            recordingStartedAt = Date()
            isRecording = true
        } catch {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    func stopRecording() -> TimeInterval {
        guard let recorder else { return 0 }
        let duration = recorder.currentTime
        recorder.stop()
        self.recorder = nil
        isRecording = false
        recordingDuration = duration
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return duration
    }

    func cancelRecording() {
        recorder?.stop()
        recorder?.deleteRecording()
        recorder = nil
        isRecording = false
        recordingDuration = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func deactivateRecordingSession() {
        cancelRecording()
    }

    func play(url: URL, identifier: String) throws {
        if case let .playing(active) = playbackState, active == identifier {
            return
        }
        stopPlayback()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        let player = try AVAudioPlayer(contentsOf: url)
        player.delegate = self
        player.prepareToPlay()
        guard player.play() else { throw Phase1ActionError.audioUnavailable }
        self.player = player
        playbackState = .playing(identifier)
        playbackStateDidChange?(playbackState)
    }

    func playAlarm(url: URL, identifier: String = "alarm-ringing") throws {
        if case let .playing(active) = playbackState, active == identifier {
            return
        }
        stopPlayback()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.duckOthers])
        try session.setActive(true)
        let player = try AVAudioPlayer(contentsOf: url)
        player.numberOfLoops = -1
        player.volume = 1.0
        player.delegate = self
        player.prepareToPlay()
        guard player.play() else { throw Phase1ActionError.audioUnavailable }
        self.player = player
        playbackState = .playing(identifier)
        playbackStateDidChange?(playbackState)
    }

    func togglePause() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            if case let .playing(identifier) = playbackState {
                playbackState = .paused(identifier)
                playbackStateDidChange?(playbackState)
            }
        } else {
            player.play()
            if case let .paused(identifier) = playbackState {
                playbackState = .playing(identifier)
                playbackStateDidChange?(playbackState)
            }
        }
    }

    var currentTime: TimeInterval {
        player?.currentTime ?? 0
    }

    var duration: TimeInterval {
        player?.duration ?? 0
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = max(0, min(time, player.duration))
    }

    func skip(by seconds: TimeInterval) {
        guard let player else { return }
        seek(to: player.currentTime + seconds)
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playbackState = .idle
        playbackStateDidChange?(playbackState)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func showVisualFallback() {
        stopPlayback()
        playbackState = .visualFallback
        playbackStateDidChange?(playbackState)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        _ = player
        _ = flag
        Task { @MainActor [weak self] in self?.stopPlayback() }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        _ = player
        _ = error
        Task { @MainActor [weak self] in self?.showVisualFallback() }
    }

    nonisolated func audioRecorderDidFinishRecording(
        _ recorder: AVAudioRecorder,
        successfully flag: Bool
    ) {
        _ = recorder
        Task { @MainActor [weak self] in
            guard let self, isRecording else { return }
            _ = flag
            // A duration-limited recorder finishing is cancellation, not an
            // implicit save: the user never approved a background finish.
            cancelRecording()
            recordingEndedUnexpectedly?()
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(
        _ recorder: AVAudioRecorder,
        error: (any Error)?
    ) {
        _ = recorder
        _ = error
        Task { @MainActor [weak self] in
            self?.cancelRecording()
            self?.recordingEndedUnexpectedly?()
        }
    }
}
