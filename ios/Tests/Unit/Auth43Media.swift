import Foundation
@testable import SleepParalysisCompanion

/// Store metadata persists across grants. Scripted inputs expire at seal.
/// Picker URLs are opaque keys and never opened.
@MainActor
final class Auth43Media {
    typealias Key = Auth42Schedules.StoreKey
    let audio = Auth43Audio()
    private var states: [Key: InstallationAudioState] = [:]
    var permission = false
    var recording: Data?
    var imports: [URL: Data] = [:]
    var downloads: [String: Data] = [:]
    private(set) var share: Auth43Audio.Handle?
    private var sharedClip: UUID?

    private func key(_ owner: Auth42Owner) -> Key {
        Key(root: owner.root, store: owner.store)
    }

    func seed(_ clips: [PersonalAudioClipMetadata], owner: Auth42Owner, bytes: [UUID: Data]) throws {
        guard states[key(owner)] == nil else { return }
        for clip in clips where clip.availability == .ready {
            guard let data = bytes[clip.id], data.count == clip.byteCount else { throw Auth34Failure.denied }
            try audio.importClip(data, id: clip.id, owner: owner)
        }
        var state = InstallationAudioState(clips: clips)
        if bytes[Auth3Owner.clipID] != nil {
            try audio.selectDefault(Auth3Owner.clipID, owner: owner)
            state.selection = .personalClip(Auth3Owner.clipID)
        }
        states[key(owner)] = state
    }

    func seal(_ owner: Auth42Owner) {
        audio.inactive(owner)
        audio.seal(owner)
        states[key(owner)]?.recording = false
        states[key(owner)]?.playback = .idle
        permission = false
        recording = nil
        imports = [:]
        downloads = [:]
        share = nil
        sharedClip = nil
    }

    func purge(_ owner: Auth42Owner) throws {
        try audio.purge(owner)
        states[key(owner)] = nil
    }

    func apply(
        _ command: InstallationAudioCommand,
        owner: Auth42Owner,
        profile: UUID
    ) throws -> InstallationAudioState {
        guard var state = states[key(owner)] else { throw Auth34Failure.denied }
        func append(_ data: Data?, source: PersonalAudioSource) throws {
            guard let data, state.clips.count < PersonalAudioPolicy.maximumClipCount,
                  data.count <= PersonalAudioPolicy.maximumByteCount else { throw Auth34Failure.denied }
            let id = UUID()
            if source == .recorded {
                try audio.stopRecording(data, id: id, owner: owner)
                state.recording = false
            } else {
                try audio.importClip(data, id: id, owner: owner)
            }
            state.clips.append(PersonalAudioClipMetadata(
                id: id,
                profileID: profile,
                source: source,
                storageFormat: .m4a,
                byteCount: Int64(data.count),
                durationMilliseconds: nil,
                createdOrImportedAt: Phase1BFixture.now,
                availability: .ready,
                protectionVersion: 1
            ))
        }
        switch command {
        case .state: break
        case .start:
            try audio.startRecording(owner: owner, permissionGranted: permission, visibleAction: true)
            state.recording = true
        case .save:
            do { try append(recording, source: .recorded) } catch {
                audio.cancelRecording(owner: owner)
                state.recording = false
            }
            recording = nil
        case .cancel:
            audio.cancelRecording(owner: owner)
            state.recording = false
            recording = nil
        case .inactive:
            audio.inactive(owner)
            state.recording = false
            state.playback = .idle
            share = nil
            recording = nil
        case let .importFile(url):
            try append(imports.removeValue(forKey: url), source: .imported)
        default:
            try updateLibrary(command, owner: owner, state: &state)
        }
        states[key(owner)] = state
        return state
    }

    private func clearShare(_ owner: Auth42Owner) throws {
        if let share {
            try audio.cleanupExport(share, owner: owner)
        }
        share = nil
        sharedClip = nil
    }

    private func updateLibrary(
        _ command: InstallationAudioCommand,
        owner: Auth42Owner,
        state: inout InstallationAudioState
    ) throws {
        switch command {
        case let .select(selection):
            if case let .personalClip(id) = selection {
                try audio.selectDefault(id, owner: owner)
            }
            state.selection = selection
        case let .delete(clip):
            guard state.clips.contains(clip) else { throw Auth34Failure.denied }
            try audio.deleteClip(clip.id, owner: owner)
            state.clips.removeAll { $0.id == clip.id }
            if state.selection == .personalClip(clip.id) {
                state.selection = nil
            }
            if sharedClip == clip.id {
                share = nil
            }
            state.playback = .idle
        case let .share(clip):
            guard state.clips.contains(clip) else { throw Auth34Failure.denied }
            try clearShare(owner)
            share = try audio.prepareExport(clip.id, owner: owner)
            sharedClip = clip.id
        case .cleanup:
            try clearShare(owner)
        default:
            try updatePlayer(command, owner: owner, state: &state)
        }
    }

    private func updatePlayer(
        _ command: InstallationAudioCommand,
        owner: Auth42Owner,
        state: inout InstallationAudioState
    ) throws {
        func play(_ selection: LocalRecoveryAudioDefault?) {
            audio.stopPlayback(owner: owner)
            do {
                switch selection {
                case let .personalClip(id):
                    _ = try audio.play(id, owner: owner)
                    state.playback = .playing(id.uuidString)
                case let .catalogItem(id):
                    _ = try audio.playCatalog(id, owner: owner)
                    state.playback = .playing(id)
                case nil:
                    state.playback = .visualFallback
                }
            } catch {
                state.playback = .visualFallback
            }
        }
        switch command {
        case let .play(clip):
            play(state.clips.contains(clip) ? .personalClip(clip.id) : nil)
        case .recover: play(state.selection)
        case .stop:
            audio.stopPlayback(owner: owner)
            state.playback = .idle
        case let .catalog(asset): play(.catalogItem(asset.id))
        case let .download(asset):
            guard asset.delivery == .downloadable, let data = downloads.removeValue(forKey: asset.id) else {
                throw Auth34Failure.denied
            }
            try audio.download(data, id: asset.id, owner: owner)
        default: throw Auth34Failure.denied
        }
    }
}
