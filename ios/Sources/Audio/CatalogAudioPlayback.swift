@preconcurrency import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class CatalogAudioPlayer {
    @ObservationIgnored private let cache: CatalogAudioCacheCoordinator?
    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var activeAssetID: String?
    private(set) var isStreamingCurrentItem = false
    var currentAssetID: String? {
        activeAssetID
    }

    @ObservationIgnored private var timeObserverToken: Any?
    @ObservationIgnored private var itemStatusObserver: NSKeyValueObservation?
    @ObservationIgnored private var loadedTimeRangesObserver: NSKeyValueObservation?
    @ObservationIgnored private var timeControlStatusObserver: NSKeyValueObservation?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var failureObserver: NSObjectProtocol?
    @ObservationIgnored private var stalledObserver: NSObjectProtocol?
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var routeChangeObserver: NSObjectProtocol?

    @ObservationIgnored private var seekGeneration: UInt64 = 0
    @ObservationIgnored private var fadeTask: Task<Void, Never>?

    @ObservationIgnored var playbackStateDidChange: (@MainActor @Sendable (CatalogAudioPlaybackState) -> Void)?

    private(set) var state: CatalogAudioPlaybackState = .idle {
        didSet {
            guard state != oldValue else { return }
            playbackStateDidChange?(state)
        }
    }

    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var bufferedProgress: Double = 0
    private(set) var isBuffering: Bool = false
    private(set) var isSeeking: Bool = false
    private(set) var targetVolume: Float = 1.0

    init(cache: CatalogAudioCacheCoordinator? = nil) {
        self.cache = cache
        observeAudioSession()
    }

    isolated deinit {
        cleanCurrentPlayer()
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
    }

    func play(asset: CatalogAudioAsset, networkAvailable: Bool) async {
        guard let cache else {
            state = .failed(asset.id, .playerItemFailed)
            return
        }

        guard !asset.isRevokedOrRetired else {
            state = .failed(asset.id, .routeUnavailable)
            return
        }

        do {
            let localURL = try await cache.localPlaybackURL(for: asset)
            if let localURL {
                try start(url: localURL, assetID: asset.id, streaming: false)
                return
            }
            guard networkAvailable else {
                state = .offlineFallback(asset.id)
                return
            }
            let previewURL = try await cache.beginPreview(for: asset)
            try start(url: previewURL, assetID: asset.id, streaming: true)
        } catch CatalogAudioBoundaryError.offline {
            state = .offlineFallback(asset.id)
        } catch {
            state = .failed(asset.id, .playerItemFailed)
        }
    }

    func play(url: URL, assetID: String, streaming: Bool) {
        do {
            try start(url: url, assetID: assetID, streaming: streaming)
        } catch {
            state = .failed(assetID, .playerItemFailed)
        }
    }

    func pause() {
        guard let player, let activeAssetID else { return }
        fadeTask?.cancel()
        fadeTask = nil
        player.pause()
        isBuffering = false
        state = .paused(activeAssetID)
    }

    func resume() {
        guard let player, let activeAssetID else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        player.volume = 0
        player.play()
        state = .playing(activeAssetID)
        beginMicroFadeIn(on: player)
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        let clampedTime: TimeInterval = if duration > 0 {
            min(max(0, time), duration)
        } else {
            max(0, time)
        }
        currentTime = clampedTime
        isSeeking = true
        seekGeneration &+= 1
        let expectedGen = seekGeneration
        let target = CMTime(seconds: clampedTime, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == expectedGen else { return }
                self.isSeeking = false
            }
        }
    }

    func skip(by seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    func setVolume(_ volume: Float) {
        fadeTask?.cancel()
        fadeTask = nil
        let clamped = max(0, min(1, volume))
        targetVolume = clamped
        player?.volume = clamped
    }

    var volume: Float {
        player?.volume ?? targetVolume
    }

    func stop() {
        cleanCurrentPlayer()
        state = .idle
        deactivateAudioSession()
    }

    @MainActor
    func upgradeToLocalFile(url: URL, assetID: String) {
        guard activeAssetID == assetID,
              isStreamingCurrentItem,
              let player
        else {
            return
        }

        let preservedTime = currentTime
        let shouldPlay = switch state {
        case .playing(assetID), .streaming(assetID):
            true
        default:
            false
        }

        detachObservers()

        let newItem = AVPlayerItem(url: url)
        isStreamingCurrentItem = false
        bufferedProgress = 1.0
        isBuffering = false
        player.replaceCurrentItem(with: newItem)
        attachItemObservers(item: newItem, player: player, assetID: assetID)

        if shouldPlay {
            try? AVAudioSession.sharedInstance().setActive(true)
            player.volume = targetVolume
            state = .playing(assetID)
        } else {
            player.pause()
            state = .paused(assetID)
        }

        if preservedTime > 0, preservedTime.isFinite {
            isSeeking = true
            seekGeneration &+= 1
            let expectedGen = seekGeneration
            let target = CMTime(seconds: preservedTime, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.seekGeneration == expectedGen else { return }
                    self.isSeeking = false
                    if shouldPlay {
                        self.player?.play()
                    } else {
                        self.player?.pause()
                    }
                }
            }
        } else if shouldPlay {
            player.play()
        }
    }

    private func detachObservers() {
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        loadedTimeRangesObserver?.invalidate()
        loadedTimeRangesObserver = nil
        timeControlStatusObserver?.invalidate()
        timeControlStatusObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let failureObserver {
            NotificationCenter.default.removeObserver(failureObserver)
            self.failureObserver = nil
        }
        if let stalledObserver {
            NotificationCenter.default.removeObserver(stalledObserver)
            self.stalledObserver = nil
        }
    }

    private func removeTimeObserver(from targetPlayer: AVPlayer?) {
        if let timeObserverToken, let targetPlayer {
            targetPlayer.removeTimeObserver(timeObserverToken)
        }
        timeObserverToken = nil
    }

    private func cleanCurrentPlayer() {
        fadeTask?.cancel()
        fadeTask = nil
        detachObservers()
        removeTimeObserver(from: player)
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        activeAssetID = nil
        isStreamingCurrentItem = false
        currentTime = 0
        duration = 0
        bufferedProgress = 0
        isBuffering = false
        isSeeking = false
        seekGeneration &+= 1
        targetVolume = 1.0
    }

    private func start(url: URL, assetID: String, streaming: Bool) throws {
        cleanCurrentPlayer()
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            let item = AVPlayerItem(url: url)
            let nextPlayer = AVPlayer(playerItem: item)
            nextPlayer.automaticallyWaitsToMinimizeStalling = true
            targetVolume = 1.0
            nextPlayer.volume = 0
            player = nextPlayer
            activeAssetID = assetID
            isStreamingCurrentItem = streaming
            isBuffering = streaming
            bufferedProgress = streaming ? 0 : 1.0
            state = streaming ? .streaming(assetID) : .playing(assetID)
            attachTimeObserver(to: nextPlayer)
            attachItemObservers(item: item, player: nextPlayer, assetID: assetID)
            nextPlayer.play()
            beginMicroFadeIn(on: nextPlayer)
        } catch {
            cleanCurrentPlayer()
            state = .failed(assetID, .playerItemFailed)
            deactivateAudioSession()
            throw CatalogAudioBoundaryError.playbackFailed
        }
    }

    private func attachTimeObserver(to targetPlayer: AVPlayer) {
        removeTimeObserver(from: targetPlayer)
        timeObserverToken = targetPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                self?.handlePeriodicTimeUpdate(time)
            }
        }
    }

    private func handlePeriodicTimeUpdate(_ time: CMTime) {
        guard let item = player?.currentItem else { return }
        let itemDuration = item.duration.seconds
        if itemDuration.isFinite, itemDuration > 0 {
            duration = itemDuration
        }
        updateBufferedProgress(for: item)
        if !isSeeking {
            let seconds = time.seconds
            if seconds.isFinite, seconds >= 0 {
                currentTime = seconds
            }
        }
    }

    private func updateBufferedProgress(for item: AVPlayerItem) {
        guard isStreamingCurrentItem else {
            if duration > 0 {
                bufferedProgress = 1.0
            }
            return
        }
        guard duration > 0 else {
            bufferedProgress = 0
            return
        }
        let maxLoadedEnd = item.loadedTimeRanges
            .map { rangeValue -> TimeInterval in
                let range = rangeValue.timeRangeValue
                let end = CMTimeGetSeconds(CMTimeAdd(range.start, range.duration))
                return end.isFinite ? end : 0
            }
            .max() ?? 0
        bufferedProgress = min(max(maxLoadedEnd / duration, 0), 1)
    }

    private func beginMicroFadeIn(on targetPlayer: AVPlayer) {
        fadeTask?.cancel()
        guard targetVolume > 0 else {
            targetPlayer.volume = 0
            return
        }
        fadeTask = Task { @MainActor [weak self, weak targetPlayer] in
            let steps = 5
            for step in 1 ... steps {
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled,
                      let self,
                      let targetPlayer,
                      self.player === targetPlayer
                else {
                    return
                }
                let fraction = Float(step) / Float(steps)
                targetPlayer.volume = self.targetVolume * fraction
            }
            if let self, let targetPlayer, self.player === targetPlayer {
                targetPlayer.volume = self.targetVolume
                self.fadeTask = nil
            }
        }
    }

    private func attachItemObservers(item: AVPlayerItem, player: AVPlayer, assetID _: String) {
        observeItemStatus(item)
        observeLoadedTimeRanges(item)
        observeTimeControlStatus(player)
        observeItemNotifications(item)
    }

    private func observeItemStatus(_ item: AVPlayerItem) {
        itemStatusObserver = item.observe(
            \.status,
            options: [.new, .initial]
        ) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      observedItem == self.player?.currentItem
                else {
                    return
                }
                self.handleItemStatusChange(observedItem)
            }
        }
    }

    private func handleItemStatusChange(_ observedItem: AVPlayerItem) {
        switch observedItem.status {
        case .readyToPlay:
            let itemDuration = observedItem.duration.seconds
            if itemDuration.isFinite, itemDuration > 0 {
                duration = itemDuration
            }
            updateBufferedProgress(for: observedItem)
            if player?.timeControlStatus == .playing {
                isBuffering = false
            }
        case .failed:
            handlePlaybackFailure()
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func observeLoadedTimeRanges(_ item: AVPlayerItem) {
        loadedTimeRangesObserver = item.observe(
            \.loadedTimeRanges,
            options: [.new]
        ) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      observedItem == self.player?.currentItem
                else {
                    return
                }
                self.updateBufferedProgress(for: observedItem)
            }
        }
    }

    private func observeTimeControlStatus(_ player: AVPlayer) {
        timeControlStatusObserver = player.observe(
            \.timeControlStatus,
            options: [.new]
        ) { [weak self] observedPlayer, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      observedPlayer == self.player,
                      let activeAssetID = self.activeAssetID
                else {
                    return
                }
                self.handleTimeControlStatusChange(observedPlayer.timeControlStatus, assetID: activeAssetID)
            }
        }
    }

    private func handleTimeControlStatusChange(_ status: AVPlayer.TimeControlStatus, assetID: String) {
        switch status {
        case .playing:
            isBuffering = false
            state = .playing(assetID)
        case .paused:
            isBuffering = false
            if case .playing = state {
                state = .paused(assetID)
            }
        case .waitingToPlayAtSpecifiedRate:
            isBuffering = isStreamingCurrentItem
            if case .playing = state, isStreamingCurrentItem {
                state = .streaming(assetID)
            }
        @unknown default:
            break
        }
    }

    private func observeItemNotifications(_ item: AVPlayerItem) {
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let activeAssetID = self.activeAssetID else {
                    return
                }
                self.isBuffering = false
                self.seek(to: 0)
                self.state = .paused(activeAssetID)
            }
        }

        failureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePlaybackFailure()
            }
        }

        stalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let activeAssetID = self.activeAssetID else { return }
                if self.isStreamingCurrentItem {
                    self.isBuffering = true
                    if case .playing = self.state {
                        self.state = .streaming(activeAssetID)
                    }
                }
            }
        }
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleInterruption(typeValue: typeValue)
            }
        }
        routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleRouteChange(reasonValue: reasonValue)
            }
        }
    }

    private func handleInterruption(typeValue: UInt?) {
        guard let typeValue,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue),
              let activeAssetID
        else { return }

        if type == .began {
            fadeTask?.cancel()
            fadeTask = nil
            player?.pause()
            isBuffering = false
            state = .interrupted(activeAssetID)
        }
        // Resume is intentionally user initiated. The app does not silently
        // restart curated audio after a call, Siri, or another interruption.
    }

    private func handleRouteChange(reasonValue: UInt?) {
        guard let reasonValue,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue),
              reason == .oldDeviceUnavailable,
              let activeAssetID
        else { return }

        fadeTask?.cancel()
        fadeTask = nil
        player?.pause()
        isBuffering = false
        state = .interrupted(activeAssetID)
    }

    private func handlePlaybackFailure() {
        guard let activeAssetID else { return }
        fadeTask?.cancel()
        fadeTask = nil
        player?.pause()
        isBuffering = false
        state = .failed(activeAssetID, .playerItemFailed)
        deactivateAudioSession()
    }

    private func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: .notifyOthersOnDeactivation
        )
    }
}
