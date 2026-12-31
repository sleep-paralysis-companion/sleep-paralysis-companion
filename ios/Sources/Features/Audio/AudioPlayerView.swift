import Network
import SwiftUI

struct AudioPlayerView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var showSleepTimerPicker = false
    @State private var showGroundingTips = false
    @State private var networkAvailable = true

    var body: some View {
        ZStack {
            playerBackground

            if dynamicTypeSize.isAccessibilitySize {
                ScrollView {
                    playerContent(compactLayout: false)
                }
            } else {
                playerContent(compactLayout: true)
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .toolbar(.hidden, for: .navigationBar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("audioPlayer.screen")
        .sheet(isPresented: $showSleepTimerPicker) {
            sleepTimerSheet
                .presentationDetents([.height(340)])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showGroundingTips) {
            groundingTipsSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .onAppear {
            ensureUnwindTrackSelected()
        }
        .task {
            #if DEBUG
                if ProcessInfo.processInfo.environment["SPC_UI_TEST_CATALOG_SCENARIO"] == "offline" {
                    networkAvailable = false
                }
            #endif
            await model.refreshSleepPlayerCatalogState(networkAvailable: networkAvailable)

            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "app.sleepcompanion.audio-player-network")
            monitor.pathUpdateHandler = { path in
                Task { @MainActor in
                    #if DEBUG
                        if ProcessInfo.processInfo.environment["SPC_UI_TEST_CATALOG_SCENARIO"] == "offline" {
                            networkAvailable = false
                            return
                        }
                    #endif
                    let satisfied = (path.status == .satisfied)
                    if networkAvailable != satisfied {
                        networkAvailable = satisfied
                        await model.refreshSleepPlayerCatalogState(networkAvailable: satisfied)
                    }
                }
            }
            monitor.start(queue: queue)

            do {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 3_600_000_000_000)
                }
            } catch {}
            monitor.cancel()
        }
    }

    private func playerContent(compactLayout: Bool) -> some View {
        VStack(spacing: 0) {
            topNavigationBar
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 14)

            if let bannerMessage {
                AudioPlayerStatusBanner(
                    message: bannerMessage,
                    canRetry: retryableFailedAsset != nil,
                    onRetry: {
                        guard let asset = retryableFailedAsset else { return }
                        AppHaptics.selectionChanged(hapticsEnabled: hapticsEnabled)
                        Task {
                            await model.downloadSleepTrack(asset)
                        }
                    },
                    onDismiss: {
                        AppHaptics.selectionChanged(hapticsEnabled: hapticsEnabled)
                        model.clearSleepPlayerFeedback()
                    }
                )
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }

            trackSelectionSection
                .padding(.bottom, 16)

            artworkSection
                .padding(.horizontal, 20)
                .padding(.bottom, 14)

            AudioPlayerNowPlayingStrip(
                title: model.activeTrackTitle,
                subtitle: model.activeTrackSubtitle,
                isBuffering: model.isPlaybackBuffering,
                isDownloaded: isActiveTrackDownloaded,
                networkAvailable: networkAvailable
            )
            .padding(.horizontal, 24)
            .padding(.bottom, 14)

            if compactLayout {
                Spacer(minLength: 4)
            }

            VStack(spacing: 0) {
                AudioPlayerScrubber(
                    currentTime: model.playbackCurrentTime,
                    duration: model.playbackDuration,
                    bufferedProgress: model.playbackBufferedProgress,
                    hapticsEnabled: hapticsEnabled,
                    onSeek: { targetTime in
                        model.seekPlayback(to: targetTime)
                    },
                    onSkip: { seconds in
                        model.skipPlayback(by: seconds)
                    }
                )
                .padding(.horizontal, 24)
                .padding(.bottom, 18)

                AudioPlayerTransportControls(
                    isPlaying: isPlaying,
                    isBuffering: model.isPlaybackBuffering,
                    hapticsEnabled: hapticsEnabled,
                    onRewind: {
                        model.skipPlayback(by: -15)
                    },
                    onPlayPause: {
                        handleMainPlaybackToggle()
                    },
                    onFastForward: {
                        model.skipPlayback(by: 15)
                    }
                )
                .padding(.bottom, 18)

                bottomUtilities
                    .padding(.horizontal, 24)
                    .padding(.bottom, 22)
            }
        }
    }

    // MARK: - Background

    private var playerBackground: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.05, green: 0.04, blue: 0.18),
                    Color(red: 0.02, green: 0.02, blue: 0.09),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            Circle()
                .fill(Color(red: 0.45, green: 0.35, blue: 0.85).opacity(0.12))
                .frame(width: 340, height: 340)
                .blur(radius: 90)
                .offset(y: -140)

            Circle()
                .fill(Color(red: 0.25, green: 0.45, blue: 0.95).opacity(0.10))
                .frame(width: 280, height: 280)
                .blur(radius: 80)
                .offset(x: 120, y: 160)

            ForEach(0 ..< 20, id: \.self) { index in
                Circle()
                    .fill(Color.white.opacity(index.isMultiple(of: 3) ? 0.65 : 0.35))
                    .frame(width: index.isMultiple(of: 5) ? 2.5 : 1.5)
                    .position(
                        x: pseudoCoord(index * 47 + 13, max: 400),
                        y: pseudoCoord(index * 71 + 29, max: 800)
                    )
                    .accessibilityHidden(true)
            }
        }
        .accessibilityHidden(true)
    }

    private func pseudoCoord(_ seed: Int, max: CGFloat) -> CGFloat {
        CGFloat((seed * 37 + 19) % Int(max))
    }

    // MARK: - Navigation Bar

    private var topNavigationBar: some View {
        HStack {
            Button {
                AppHaptics.secondaryCTA(hapticsEnabled: hapticsEnabled)
                if !model.path.isEmpty {
                    model.setPath(Array(model.path.dropLast()))
                } else {
                    dismiss()
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Color(red: 0.12, green: 0.10, blue: 0.28).opacity(0.6))
                    .clipShape(Circle())
                    .overlay {
                        Circle().stroke(Color.white.opacity(0.15), lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to home")
            .accessibilityIdentifier("audioPlayer.back")

            Spacer()

            Text("Sleep Player")
                .font(AppFont.inter(size: 20, relativeTo: .headline, weight: .bold))
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)

            Spacer()

            Menu {
                Button {
                    model.open(.curatedAudioLibrary)
                } label: {
                    Label(
                        "Browse Audio Library",
                        systemImage: model.checkAccess(for: .curatedAudio) ? "music.note.list" : "lock.fill"
                    )
                }
                .accessibilityIdentifier("audioPlayer.menu.curatedLibrary")

                Button {
                    model.open(.audioLibrary)
                } label: {
                    Label(
                        "Personal Recordings",
                        systemImage: model.checkAccess(for: .personalAudio) ? "mic" : "lock.fill"
                    )
                }
                .accessibilityIdentifier("audioPlayer.menu.personalAudio")
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Color(red: 0.12, green: 0.10, blue: 0.28).opacity(0.6))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.white.opacity(0.15), lineWidth: 1)
                    }
            }
            .accessibilityLabel("More options")
            .accessibilityIdentifier("audioPlayer.openLibrary")
        }
    }

    // MARK: - Track Selection Section

    private var trackSelectionSection: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(model.sleepPlayerTracks) { asset in
                    AudioPlayerTrackPill(
                        asset: asset,
                        isActive: isCurrentTrack(id: asset.id),
                        isPlaying: isTrackPlaying(id: asset.id),
                        cacheState: model.sleepTrackCacheState(for: asset, networkAvailable: networkAvailable),
                        downloadProgress: model.sleepTrackDownloadProgress(for: asset),
                        hapticsEnabled: hapticsEnabled,
                        onPlayTap: {
                            let performPlay = {
                                if isCurrentTrack(id: asset.id) {
                                    AppHaptics.playbackToggle(hapticsEnabled: hapticsEnabled)
                                    model.togglePlayback()
                                } else {
                                    AppHaptics.selectionChanged(hapticsEnabled: hapticsEnabled)
                                    model.playCatalogAsset(asset)
                                }
                            }
                            if asset.delivery == .downloadable {
                                model.executeGated(capability: .curatedAudio, action: performPlay)
                            } else {
                                performPlay()
                            }
                        },
                        onDownload: {
                            model.executeGated(capability: .curatedAudio) {
                                Task {
                                    await model.downloadSleepTrack(asset)
                                }
                            }
                        },
                        onCancelDownload: {
                            model.cancelSleepTrackDownload(asset)
                        },
                        onRemoveDownload: {
                            Task {
                                await model.removeSleepTrackDownload(asset, networkAvailable: networkAvailable)
                            }
                        }
                    )
                }
            }
            .padding(.horizontal, 20)
        }
        .accessibilityIdentifier("audioPlayer.trackList")
    }

    // MARK: - Artwork Section

    private var artworkSection: some View {
        Image("SleepPlayerArtwork", bundle: .main)
            .resizable()
            .aspectRatio(805.0 / 638.0, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: 280)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(
                        isPlaying
                            ? HomeScreenPalette.accent.opacity(0.38)
                            : Color.white.opacity(0.08),
                        lineWidth: isPlaying ? 1.5 : 1
                    )
            }
            .shadow(
                color: isPlaying
                    ? HomeScreenPalette.accent.opacity(0.32)
                    : Color.black.opacity(0.45),
                radius: isPlaying ? 22 : 18,
                y: 8
            )
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: isPlaying)
            .accessibilityLabel("Moonlit ocean nightscape artwork")
    }

    // MARK: - Bottom Utilities

    private var bottomUtilities: some View {
        HStack(spacing: 16) {
            Button {
                AppHaptics.secondaryCTA(hapticsEnabled: hapticsEnabled)
                showSleepTimerPicker = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "timer")
                        .font(.system(size: 15, weight: .medium))
                    if let remaining = model.sleepTimerRemaining {
                        Text(AudioPlayerTimeFormatter.formatTimer(remaining))
                            .font(AppFont.inter(size: 14, relativeTo: .footnote, weight: .semibold))
                    } else {
                        Text("Fade Timer")
                            .font(AppFont.inter(size: 14, relativeTo: .footnote, weight: .medium))
                    }
                }
                .foregroundStyle(
                    model.sleepTimerRemaining != nil
                        ? HomeScreenPalette.accent
                        : HomeScreenPalette.textSecondary
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(HomeScreenPalette.cardSecondary.opacity(0.85))
                .clipShape(Capsule())
                .overlay {
                    Capsule().stroke(HomeScreenPalette.cardBorder, lineWidth: 1)
                }
            }
            .buttonStyle(AudioPlayerPressButtonStyle())
            .accessibilityLabel("Set sleep timer")
            .accessibilityIdentifier("audioPlayer.sleepTimer")

            Button {
                AppHaptics.secondaryCTA(hapticsEnabled: hapticsEnabled)
                showGroundingTips = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 15, weight: .medium))
                    Text("Grounding")
                        .font(AppFont.inter(size: 14, relativeTo: .footnote, weight: .medium))
                }
                .foregroundStyle(HomeScreenPalette.textSecondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(HomeScreenPalette.cardSecondary.opacity(0.85))
                .clipShape(Capsule())
                .overlay {
                    Capsule().stroke(HomeScreenPalette.cardBorder, lineWidth: 1)
                }
            }
            .buttonStyle(AudioPlayerPressButtonStyle())
            .accessibilityLabel("Grounding support")
            .accessibilityIdentifier("audioPlayer.groundingTips")
        }
    }

    // MARK: - Sheets

    private var sleepTimerSheet: some View {
        ZStack {
            HomeScreenPalette.backgroundTop.ignoresSafeArea()

            VStack(spacing: 18) {
                Text("Sleep Fade-Away Timer")
                    .font(AppFont.latoBold(size: 20, relativeTo: .headline))
                    .foregroundStyle(.white)
                    .padding(.top, 16)

                Text("Audio will gently fade out and stop after the selected duration.")
                    .font(AppFont.inter(size: 14, relativeTo: .footnote))
                    .foregroundStyle(HomeScreenPalette.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        timerButton(minutes: 15, label: "15m")
                        timerButton(minutes: 30, label: "30m")
                        timerButton(minutes: 45, label: "45m")
                        timerButton(minutes: 60, label: "60m")
                    }

                    Button {
                        AppHaptics.selectionChanged(hapticsEnabled: hapticsEnabled)
                        model.setSleepTimerToEndOfTrack()
                        showSleepTimerPicker = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 13, weight: .medium))
                            Text("End of track")
                                .font(AppFont.inter(size: 15, relativeTo: .body, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(HomeScreenPalette.card)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(HomeScreenPalette.cardBorder, lineWidth: 1.2)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("audioPlayer.timer.endOfTrack")
                }
                .padding(.horizontal, 20)

                if model.sleepTimerRemaining != nil {
                    Button("Turn Off Timer") {
                        AppHaptics.secondaryCTA(hapticsEnabled: hapticsEnabled)
                        model.cancelSleepTimer()
                        showSleepTimerPicker = false
                    }
                    .font(AppFont.inter(size: 14, relativeTo: .footnote, weight: .semibold))
                    .foregroundStyle(Color.red.opacity(0.85))
                    .padding(.top, 4)
                }
            }
            .padding(.bottom, 16)
        }
    }

    private func timerButton(minutes: Int, label: String) -> some View {
        Button {
            AppHaptics.selectionChanged(hapticsEnabled: hapticsEnabled)
            model.setSleepTimer(minutes: minutes)
            showSleepTimerPicker = false
        } label: {
            Text(label)
                .font(AppFont.inter(size: 16, relativeTo: .body, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(HomeScreenPalette.card)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(HomeScreenPalette.cardBorder, lineWidth: 1.2)
                }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("audioPlayer.timer.\(minutes)m")
    }

    private var groundingTipsSheet: some View {
        ZStack {
            HomeScreenPalette.backgroundTop.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Grounding Support")
                        .font(AppFont.latoBold(size: 20, relativeTo: .title3))
                        .foregroundStyle(.white)
                    Spacer()
                    Button {
                        showGroundingTips = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(HomeScreenPalette.textSecondary)
                    }
                }

                Text("When feeling fear or disorientation, use the 5-4-3-2-1 technique:")
                    .font(AppFont.inter(size: 15, relativeTo: .body))
                    .foregroundStyle(HomeScreenPalette.textSecondary)

                VStack(alignment: .leading, spacing: 10) {
                    groundingStep(number: "5", text: "Look around for 5 things you can see.")
                    groundingStep(number: "4", text: "Notice 4 things you can physically feel.")
                    groundingStep(number: "3", text: "Listen for 3 distinct sounds around you.")
                    groundingStep(number: "2", text: "Notice 2 things you can smell.")
                    groundingStep(number: "1", text: "Take 1 slow, deep, relaxing breath.")
                }

                Spacer()
            }
            .padding(24)
        }
    }

    private func groundingStep(number: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(number)
                .font(AppFont.latoBold(size: 16, relativeTo: .headline))
                .foregroundStyle(HomeScreenPalette.accent)
                .frame(width: 28, height: 28)
                .background(HomeScreenPalette.card)
                .clipShape(Circle())
                .overlay {
                    Circle().stroke(HomeScreenPalette.cardBorder, lineWidth: 1)
                }

            Text(text)
                .font(AppFont.inter(size: 15, relativeTo: .body))
                .foregroundStyle(.white)
        }
    }

    // MARK: - Helpers

    private var hapticsEnabled: Bool {
        model.settings?.hapticsEnabled != false
    }

    private var bannerMessage: String? {
        model.sleepPlayerDownloadError ?? model.feedbackMessage
    }

    private var retryableFailedAsset: CatalogAudioAsset? {
        if let active = model.selectedCatalogAsset,
           active.delivery == .downloadable,
           model.sleepTrackCacheState(for: active, networkAvailable: networkAvailable) == .downloadFailed
        {
            return active
        }
        return model.sleepPlayerTracks.first { asset in
            asset.delivery == .downloadable &&
                model.sleepTrackCacheState(for: asset, networkAvailable: networkAvailable) == .downloadFailed
        }
    }

    private var isActiveTrackDownloaded: Bool {
        if let selected = model.selectedCatalogAsset {
            return model.isSleepTrackDownloaded(selected)
        }
        if let defaultAsset = model.sleepPlayerTracks.first(where: { isCurrentTrack(id: $0.id) }) {
            return model.isSleepTrackDownloaded(defaultAsset)
        }
        return true
    }

    private var isPlaying: Bool {
        switch model.playbackState {
        case .playing("quick-unwind"), .playing("slow-unwind"):
            true
        default:
            false
        }
    }

    // MARK: - Wind-Down Guard & Playback Safety

    func ensureUnwindTrackSelected() {
        let currentID = model.selectedCatalogAsset?.id
        if currentID != "quick-unwind", currentID != "slow-unwind" {
            let isSecondSleepActive = switch model.playbackState {
            case let .playing(id), let .paused(id):
                id == "second-sleep"
            default:
                currentID == "second-sleep"
            }

            if isSecondSleepActive {
                model.stopPlayback()
            }

            let preferredTrackID = switch model.playbackState {
            case .playing("slow-unwind"), .paused("slow-unwind"):
                "slow-unwind"
            case .playing("quick-unwind"), .paused("quick-unwind"):
                "quick-unwind"
            default:
                model.settings?.defaultSleepSupport == .longSleepAid ? "slow-unwind" : "quick-unwind"
            }

            if let asset = model.sleepPlayerTracks.first(where: { $0.id == preferredTrackID })
                ?? CatalogAudioManifest.bundled.assets.first(where: { $0.id == preferredTrackID })
            {
                model.selectCatalogAsset(asset)
            }
        }
    }

    func handleMainPlaybackToggle() {
        ensureUnwindTrackSelected()
        switch model.playbackState {
        case .playing("quick-unwind"), .playing("slow-unwind"):
            model.togglePlayback()
        case .paused("quick-unwind"), .paused("slow-unwind"):
            model.togglePlayback()
        default:
            if let asset = model.selectedCatalogAsset, asset.id == "quick-unwind" || asset.id == "slow-unwind" {
                model.playCatalogAsset(asset)
            } else {
                let preferredTrackID = model.settings?.defaultSleepSupport == .longSleepAid
                    ? "slow-unwind"
                    : "quick-unwind"
                if let asset = model.sleepPlayerTracks.first(where: { $0.id == preferredTrackID })
                    ?? CatalogAudioManifest.bundled.assets.first(where: { $0.id == preferredTrackID })
                {
                    model.playCatalogAsset(asset)
                }
            }
        }
    }

    private func isCurrentTrack(id: String) -> Bool {
        if let selected = model.selectedCatalogAsset {
            return selected.id == id
        }
        if case let .playing(currentID) = model.playbackState {
            return currentID == id
        }
        if case let .paused(currentID) = model.playbackState {
            return currentID == id
        }
        return id == "quick-unwind"
    }

    private func isTrackPlaying(id: String) -> Bool {
        if isCurrentTrack(id: id) {
            switch model.playbackState {
            case .playing:
                return true
            default:
                return false
            }
        }
        return false
    }
}
