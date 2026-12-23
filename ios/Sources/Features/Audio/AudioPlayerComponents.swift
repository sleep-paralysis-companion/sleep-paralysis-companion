import SwiftUI

nonisolated enum AudioPlayerTimeFormatter {
    static func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "00:00" }
        let total = max(0, Int(seconds))
        let hours = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    static func formatRemainingTime(current: TimeInterval, duration: TimeInterval) -> String {
        guard current.isFinite, duration.isFinite, duration > 0 else { return "-00:00" }
        let remaining = max(0, Int(duration - max(0, current)))
        let hours = remaining / 3600
        let mins = (remaining % 3600) / 60
        let secs = remaining % 60
        if hours > 0 {
            return String(format: "-%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "-%02d:%02d", mins, secs)
    }

    static func formatTimer(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "0:00" }
        let total = max(0, Int(seconds))
        let hours = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }

    static func clampedScrubProgress(locationX: CGFloat, width: CGFloat) -> Double {
        guard width > 0, locationX.isFinite else { return 0 }
        return Double(min(max(0, locationX / width), 1))
    }
}

struct AudioPlayerPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .opacity(configuration.isPressed ? 0.85 : 1.0)
            .animation(
                reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.78),
                value: configuration.isPressed
            )
    }
}

struct AudioPlayerWaveformBars: View {
    let isPlaying: Bool
    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animatePulse = false

    private let restingHeights: [CGFloat] = [6, 12, 8]
    private let activeHeights: [CGFloat] = [13, 6, 11]

    var body: some View {
        HStack(alignment: .bottom, spacing: 2.5) {
            ForEach(0 ..< 3, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(color)
                    .frame(width: 2.5, height: barHeight(for: index))
                    .animation(barAnimation(for: index), value: animatePulse)
            }
        }
        .frame(width: 14, height: 14, alignment: .bottom)
        .accessibilityHidden(true)
        .onAppear {
            updateAnimationState()
        }
        .onChange(of: isPlaying) { _, _ in
            updateAnimationState()
        }
        .onChange(of: reduceMotion) { _, _ in
            updateAnimationState()
        }
    }

    private func barHeight(for index: Int) -> CGFloat {
        guard isPlaying, !reduceMotion else {
            return restingHeights[index]
        }
        return animatePulse ? activeHeights[index] : restingHeights[index]
    }

    private func barAnimation(for index: Int) -> Animation? {
        guard isPlaying, !reduceMotion else { return nil }
        let duration = 0.45 + Double(index) * 0.14
        return .easeInOut(duration: duration).repeatForever(autoreverses: true)
    }

    private func updateAnimationState() {
        animatePulse = isPlaying && !reduceMotion
    }
}

struct AudioPlayerNowPlayingStrip: View {
    let title: String
    let subtitle: String
    let isBuffering: Bool
    let isDownloaded: Bool
    let networkAvailable: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    titleStack
                    statusBadge
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    titleStack
                    Spacer(minLength: 8)
                    statusBadge
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleStack: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(AppFont.inter(size: 16, relativeTo: .headline, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)

            Text(subtitle)
                .font(AppFont.inter(size: 13, relativeTo: .subheadline, weight: .regular))
                .foregroundStyle(HomeScreenPalette.textSecondary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 6) {
            if isBuffering {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white)
                Text("Buffering...")
            } else if isDownloaded {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(red: 0.45, green: 0.75, blue: 0.65))
                Text("Offline ready")
            } else if networkAvailable {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HomeScreenPalette.iconTint)
                Text("Streaming")
            } else {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.orange.opacity(0.9))
                Text("Offline — download required")
            }
        }
        .font(AppFont.inter(size: 11, relativeTo: .caption2, weight: .semibold))
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(red: 0.12, green: 0.10, blue: 0.28).opacity(0.75))
        .clipShape(Capsule())
        .overlay {
            Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("audioPlayer.statusBadge")
    }
}

struct AudioPlayerStatusBanner: View {
    let message: String
    let canRetry: Bool
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.orange.opacity(0.95))
                .accessibilityHidden(true)

            Text(message)
                .font(AppFont.inter(size: 12, relativeTo: .caption, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if canRetry {
                Button("Retry", action: onRetry)
                    .font(AppFont.inter(size: 12, relativeTo: .caption, weight: .bold))
                    .foregroundStyle(HomeScreenPalette.iconTint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.10))
                    .clipShape(Capsule())
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("audioPlayer.statusBanner.retry")
            }

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(HomeScreenPalette.textSecondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss message")
            .accessibilityIdentifier("audioPlayer.statusBanner.dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(red: 0.18, green: 0.11, blue: 0.26).opacity(0.92))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("audioPlayer.statusBanner")
    }
}

struct AudioPlayerTrackPill: View {
    let asset: CatalogAudioAsset
    let isActive: Bool
    let isPlaying: Bool
    let cacheState: AudioCacheState
    let downloadProgress: Double
    let hapticsEnabled: Bool
    let onPlayTap: () -> Void
    let onDownload: () -> Void
    let onCancelDownload: () -> Void
    let onRemoveDownload: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onPlayTap) {
                HStack(spacing: 8) {
                    if isPlaying {
                        AudioPlayerWaveformBars(isPlaying: true, color: iconColor)
                    } else {
                        Image(systemName: iconName)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(iconColor)
                    }

                    Text(asset.title)
                        .font(AppFont.inter(size: 13, relativeTo: .subheadline, weight: .semibold))
                        .foregroundStyle(isActive ? .white : HomeScreenPalette.textSecondary)
                        .lineLimit(1)
                }
                .padding(.leading, 16)
                .padding(.trailing, 4)
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(AudioPlayerPressButtonStyle())
            .accessibilityIdentifier("audioPlayer.track.\(asset.id)")
            .accessibilityLabel(asset.title)
            .accessibilityHint(isPlaying ? "Pauses audio" : "Plays \(asset.title)")

            trailingControl
                .padding(.trailing, 8)
        }
        .frame(minWidth: 170, minHeight: 48)
        .background {
            if isActive {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(red: 0.16, green: 0.24, blue: 0.42).opacity(0.85))
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(red: 0.10, green: 0.08, blue: 0.24).opacity(0.65))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    isActive
                        ? Color(red: 0.35, green: 0.58, blue: 0.95)
                        : Color(red: 0.22, green: 0.16, blue: 0.42).opacity(0.7),
                    lineWidth: isActive ? 1.5 : 1
                )
        }
        .shadow(
            color: isActive ? Color(red: 0.35, green: 0.58, blue: 0.95).opacity(0.28) : .clear,
            radius: 10,
            y: 3
        )
    }

    @ViewBuilder
    private var trailingControl: some View {
        if asset.delivery == .bundled {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(red: 0.45, green: 0.75, blue: 0.65).opacity(0.85))
                .frame(width: 44, height: 44)
                .accessibilityLabel("Included with app")
        } else {
            switch cacheState {
            case .downloadQueued:
                Button {
                    AppHaptics.selectionChanged(hapticsEnabled: hapticsEnabled)
                    onCancelDownload()
                } label: {
                    ZStack {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                            .scaleEffect(0.85)
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Download queued")
                .accessibilityHint("Double tap to cancel download")
                .accessibilityIdentifier("audioPlayer.progress.\(asset.id)")

            case .downloading:
                Button {
                    AppHaptics.selectionChanged(hapticsEnabled: hapticsEnabled)
                    onCancelDownload()
                } label: {
                    ZStack {
                        ProgressView(value: downloadProgress)
                            .progressViewStyle(.circular)
                            .tint(.white)
                            .scaleEffect(0.85)
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Downloading \(Int(downloadProgress * 100))%")
                .accessibilityHint("Double tap to cancel download")
                .accessibilityIdentifier("audioPlayer.progress.\(asset.id)")

            case .downloadFailed:
                Button {
                    AppHaptics.selectionChanged(hapticsEnabled: hapticsEnabled)
                    onDownload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry download for offline listening")
                .accessibilityIdentifier("audioPlayer.retryDownload.\(asset.id)")

            case .availableOffline, .verified:
                Menu {
                    Section {
                        Text(
                            "Offline size: " +
                                ByteCountFormatter.string(fromByteCount: asset.byteCount, countStyle: .file)
                        )
                    }
                    Button(role: .destructive) {
                        AppHaptics.warning(hapticsEnabled: hapticsEnabled)
                        onRemoveDownload()
                    } label: {
                        Label("Remove offline download", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(red: 0.45, green: 0.75, blue: 0.65))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Available offline. Options")
                .accessibilityIdentifier("audioPlayer.offlineMenu.\(asset.id)")

            default:
                Button {
                    AppHaptics.selectionChanged(hapticsEnabled: hapticsEnabled)
                    onDownload()
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Download \(asset.title) for offline listening")
                .accessibilityIdentifier("audioPlayer.download.\(asset.id)")
            }
        }
    }

    private var iconName: String {
        switch asset.id {
        case "slow-unwind":
            "moon.fill"
        default:
            "bolt.fill"
        }
    }

    private var iconColor: Color {
        switch asset.id {
        case "slow-unwind":
            Color(red: 0.95, green: 0.85, blue: 0.45)
        default:
            Color(red: 1.0, green: 0.78, blue: 0.22)
        }
    }
}

struct AudioPlayerScrubber: View {
    let currentTime: TimeInterval
    let duration: TimeInterval
    let bufferedProgress: Double
    let hapticsEnabled: Bool
    let onSeek: (TimeInterval) -> Void
    let onSkip: (TimeInterval) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSeeking = false
    @State private var seekValue: TimeInterval = 0
    @State private var showRemainingTime = false

    private var hasValidDuration: Bool {
        duration > 0
    }

    private var safeDuration: TimeInterval {
        max(duration, 1)
    }

    private var displayCurrent: TimeInterval {
        isSeeking ? seekValue : currentTime
    }

    private var progress: Double {
        hasValidDuration ? min(max(displayCurrent / safeDuration, 0), 1) : 0
    }

    private var clampedBuffered: Double {
        min(max(bufferedProgress, 0), 1)
    }

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geometry in
                let width = geometry.size.width
                let thumbSize: CGFloat = isSeeking ? 18 : 12
                let thumbOffset = max(0, min(width - thumbSize, width * CGFloat(progress) - thumbSize / 2))

                ZStack(alignment: .leading) {
                    if isSeeking {
                        Text(AudioPlayerTimeFormatter.formatTime(seekValue))
                            .font(AppFont.inter(size: 11, relativeTo: .caption2, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color(red: 0.20, green: 0.18, blue: 0.40).opacity(0.95))
                            .clipShape(Capsule())
                            .overlay {
                                Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1)
                            }
                            .offset(
                                x: max(0, min(max(0, width - 56), width * CGFloat(progress) - 28)),
                                y: -24
                            )
                            .allowsHitTesting(false)
                    }

                    Capsule()
                        .fill(Color(red: 0.16, green: 0.15, blue: 0.30))
                        .frame(height: 5)

                    Capsule()
                        .fill(Color.white.opacity(0.22))
                        .frame(width: max(0, width * CGFloat(clampedBuffered)), height: 5)

                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.45, green: 0.55, blue: 0.95),
                                    Color(red: 0.65, green: 0.50, blue: 0.95),
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(0, width * CGFloat(progress)), height: 5)

                    Circle()
                        .fill(.white)
                        .frame(width: thumbSize, height: thumbSize)
                        .shadow(color: Color.black.opacity(0.35), radius: 4, y: 1)
                        .offset(x: thumbOffset)
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.78),
                            value: isSeeking
                        )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard width > 0 else { return }
                            if !isSeeking {
                                isSeeking = true
                            }
                            let percent = AudioPlayerTimeFormatter.clampedScrubProgress(
                                locationX: value.location.x,
                                width: width
                            )
                            seekValue = percent * safeDuration
                        }
                        .onEnded { value in
                            guard width > 0 else {
                                isSeeking = false
                                return
                            }
                            let percent = AudioPlayerTimeFormatter.clampedScrubProgress(
                                locationX: value.location.x,
                                width: width
                            )
                            let targetTime = percent * safeDuration
                            onSeek(targetTime)
                            isSeeking = false
                        }
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Playback position")
                .accessibilityValue(
                    "\(AudioPlayerTimeFormatter.formatTime(displayCurrent)) of " +
                        AudioPlayerTimeFormatter.formatTime(hasValidDuration ? duration : 0)
                )
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment:
                        AppHaptics.stepAdjustment(direction: .increase, hapticsEnabled: hapticsEnabled)
                        onSkip(15)
                    case .decrement:
                        AppHaptics.stepAdjustment(direction: .decrease, hapticsEnabled: hapticsEnabled)
                        onSkip(-15)
                    @unknown default:
                        break
                    }
                }
            }
            .frame(height: 28)

            HStack {
                Text(AudioPlayerTimeFormatter.formatTime(displayCurrent))
                    .font(AppFont.inter(size: 13, relativeTo: .caption, weight: isSeeking ? .bold : .medium))
                    .foregroundStyle(isSeeking ? .white : HomeScreenPalette.textSecondary)

                Spacer()

                Button {
                    AppHaptics.selectionChanged(hapticsEnabled: hapticsEnabled)
                    showRemainingTime.toggle()
                } label: {
                    Text(
                        showRemainingTime
                            ? AudioPlayerTimeFormatter.formatRemainingTime(
                                current: displayCurrent,
                                duration: hasValidDuration ? duration : 0
                            )
                            : AudioPlayerTimeFormatter.formatTime(hasValidDuration ? duration : 0)
                    )
                    .font(AppFont.inter(size: 13, relativeTo: .caption, weight: .medium))
                    .foregroundStyle(HomeScreenPalette.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showRemainingTime ? "Remaining time" : "Total duration")
                .accessibilityHint("Double tap to switch between remaining and total time")
                .accessibilityIdentifier("audioPlayer.durationToggle")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("audioPlayer.scrubber")
    }
}

struct AudioPlayerTransportControls: View {
    let isPlaying: Bool
    let isBuffering: Bool
    let hapticsEnabled: Bool
    let onRewind: () -> Void
    let onPlayPause: () -> Void
    let onFastForward: () -> Void

    var body: some View {
        HStack(spacing: 34) {
            Button {
                AppHaptics.stepAdjustment(direction: .decrease, hapticsEnabled: hapticsEnabled)
                onRewind()
            } label: {
                ZStack {
                    Circle()
                        .fill(Color(red: 0.13, green: 0.13, blue: 0.30).opacity(0.75))
                        .frame(width: 58, height: 58)
                        .overlay {
                            Circle().stroke(Color.white.opacity(0.12), lineWidth: 1)
                        }

                    Image(systemName: "gobackward.15")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .buttonStyle(AudioPlayerPressButtonStyle())
            .accessibilityLabel("Rewind 15 seconds")
            .accessibilityIdentifier("audioPlayer.rewind")

            Button {
                AppHaptics.playbackToggle(hapticsEnabled: hapticsEnabled)
                onPlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.58, green: 0.52, blue: 0.85),
                                    Color(red: 0.38, green: 0.50, blue: 0.80),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 78, height: 78)
                        .shadow(color: Color(red: 0.48, green: 0.45, blue: 0.85).opacity(0.55), radius: 18, y: 4)

                    if isBuffering {
                        Circle()
                            .stroke(Color.white.opacity(0.28), lineWidth: 2)
                            .frame(width: 84, height: 84)

                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                            .scaleEffect(1.05)
                    } else {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(x: isPlaying ? 0 : 2)
                    }
                }
            }
            .buttonStyle(AudioPlayerPressButtonStyle())
            .accessibilityLabel(isPlaying ? "Pause audio" : "Play audio")
            .accessibilityIdentifier("audioPlayer.playPause")

            Button {
                AppHaptics.stepAdjustment(direction: .increase, hapticsEnabled: hapticsEnabled)
                onFastForward()
            } label: {
                ZStack {
                    Circle()
                        .fill(Color(red: 0.13, green: 0.13, blue: 0.30).opacity(0.75))
                        .frame(width: 58, height: 58)
                        .overlay {
                            Circle().stroke(Color.white.opacity(0.12), lineWidth: 1)
                        }

                    Image(systemName: "goforward.15")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .buttonStyle(AudioPlayerPressButtonStyle())
            .accessibilityLabel("Fast forward 15 seconds")
            .accessibilityIdentifier("audioPlayer.fastForward")
        }
    }
}
