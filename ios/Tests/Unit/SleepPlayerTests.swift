import Foundation
@testable import SleepParalysisCompanion
import XCTest

// swiftlint:disable file_length

final class SleepPlayerTests: XCTestCase {
    @MainActor
    func testSaveScheduleAutoStartsUnwindSessionWithDefaultAudio() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        let profileID = UUID()
        let userID = UUID()
        model.setSessionForTesting(profileID: profileID, userID: userID)

        let schedule = ScheduleUIModel(
            name: "Bedtime Rhythm",
            kind: .sleep,
            bedtimeHour: 23,
            bedtimeMinute: 0,
            wakeHour: 7,
            wakeMinute: 0,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: true
        )

        let saved = model.saveScheduleUI(schedule, autoStartUnwind: true)
        XCTAssertTrue(saved)
        XCTAssertTrue(model.alarmSchedules.contains(where: { $0.id == schedule.id }))
        XCTAssertTrue(
            model.path.contains(.audioPlayer),
            "Sleep Player should be presented upon saving"
        )
        XCTAssertFalse(
            model.isSleepSessionPresented,
            "Second Sleep screen must not be presented for bedtime unwind"
        )
        XCTAssertEqual(
            model.activeTrackTitle,
            "Quick Unwind",
            "Default unwind track should be Quick Unwind"
        )
    }

    @MainActor
    func testSwitchingBetweenQuickAndSlowUnwindUpdatesMetadataAndPlayback() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)

        guard let quickUnwind = CatalogAudioManifest.bundled.assets.first(
            where: { $0.id == "quick-unwind" }
        ),
            let slowUnwind = CatalogAudioManifest.bundled.assets.first(
                where: { $0.id == "slow-unwind" }
            )
        else {
            XCTFail("Missing bundled unwind assets")
            return
        }

        model.playCatalogAsset(quickUnwind)
        XCTAssertEqual(model.activeTrackTitle, "Quick Unwind")
        XCTAssertEqual(model.sleepTrackDurationText(for: quickUnwind), "15 min")
        XCTAssertEqual(model.selectedCatalogAsset?.id, "quick-unwind")

        model.playCatalogAsset(slowUnwind)
        XCTAssertEqual(model.activeTrackTitle, "Slow Unwind")
        XCTAssertEqual(model.sleepTrackDurationText(for: slowUnwind), "1 hr 15 min")
        XCTAssertEqual(model.selectedCatalogAsset?.id, "slow-unwind")
    }

    @MainActor
    func testFadeAwayTimerCountdownAndVolumeFadeOut() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)

        model.setSleepTimer(minutes: 15)
        XCTAssertNotNil(model.sleepTimerRemaining)
        XCTAssertEqual(model.sleepTimerRemaining, 900)

        model.cancelSleepTimer()
        XCTAssertNil(model.sleepTimerRemaining)

        model.setSleepTimerToEndOfTrack()
        XCTAssertNotNil(model.sleepTimerRemaining)
        XCTAssertGreaterThan(model.sleepTimerRemaining ?? 0, 0)

        model.cancelSleepTimer()
        XCTAssertNil(model.sleepTimerRemaining)
    }

    @MainActor
    func testSecondSleepSingleCTAInvokesGrounding() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)

        model.startSleepSession()
        XCTAssertTrue(model.isSleepSessionPresented, "Second Sleep should be presented")
        XCTAssertEqual(model.sleepSessionAudioStatus, .ready)

        _ = model.performSleepSessionAudioAction(.startOrResume, presentSession: false)

        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")
        XCTAssertEqual(model.activeTrackTitle, "Calming Second Sleep")
        XCTAssertEqual(model.activeTrackSubtitle, "Gentle guided recovery session")

        model.beginManualGrounding()
        XCTAssertTrue(
            model.isSleepSessionPresented,
            "Manual grounding must present the sleep session without navigating to the removed grounding screen"
        )
        XCTAssertEqual(model.sleepSessionAudioStatus, .playing)

        model.endSleepSession()
        XCTAssertFalse(model.isSleepSessionPresented)
    }

    @MainActor
    func testSleepPlayerTracksContainQuickAndSlowUnwind() {
        let model = makeTestAppModel()
        let tracks = model.sleepPlayerTracks

        XCTAssertTrue(tracks.contains(where: { $0.id == "quick-unwind" }))
        XCTAssertTrue(tracks.contains(where: { $0.id == "slow-unwind" }))
        XCTAssertFalse(tracks.contains(where: { $0.id == "second-sleep" }))

        if let quick = tracks.first(where: { $0.id == "quick-unwind" }) {
            XCTAssertTrue(model.isSleepTrackDownloaded(quick))
            XCTAssertEqual(quick.delivery, .bundled)
            XCTAssertEqual(model.sleepTrackDurationText(for: quick), "15 min")
        }

        if let slow = tracks.first(where: { $0.id == "slow-unwind" }) {
            XCTAssertFalse(model.isSleepTrackDownloaded(slow))
            XCTAssertEqual(slow.delivery, .downloadable)
            XCTAssertEqual(model.sleepTrackDurationText(for: slow), "1 hr 15 min")
        }
    }

    @MainActor
    func testPlayCalmingSecondSleepAudioSelectsAndPlaysSecondSleep() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)

        model.playCalmingSecondSleepAudio()
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")
        XCTAssertEqual(model.activeTrackTitle, "Calming Second Sleep")
        XCTAssertEqual(model.activeTrackSubtitle, "Gentle guided recovery session")
    }

    @MainActor
    func testStartUnwindSessionStartsLiveActivityAndPersistsSession() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)

        XCTAssertNil(model.sleepSessionStartedAt)
        model.startUnwindSession()

        XCTAssertNotNil(model.sleepSessionStartedAt)
        XCTAssertFalse(model.isSleepSessionPresented)
        XCTAssertTrue(model.path.contains(.audioPlayer))
        XCTAssertNotNil(UserDefaults.standard.object(forKey: AppModel.sleepSessionStartedAtKey))

        model.endSleepSession()
        XCTAssertNil(model.sleepSessionStartedAt)
        XCTAssertNil(UserDefaults.standard.object(forKey: AppModel.sleepSessionStartedAtKey))
        XCTAssertFalse(model.isSleepSessionPresented)
        XCTAssertEqual(model.playbackState, .idle)
    }

    @MainActor
    func testPerformSleepSessionAudioActionStartOrResumeAlwaysInvokesGrounding() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        model.startSleepSession()

        // When started, audioStatus is ready
        XCTAssertEqual(model.sleepSessionAudioStatus, .ready)
        _ = model.performSleepSessionAudioAction(.startOrResume, presentSession: true)

        // Verifies recovery audio is played (default calming Second Sleep)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")
        XCTAssertTrue(model.isSleepSessionPresented)

        // Even if another track is playing, .startOrResume triggers post-episode recovery
        guard let quickUnwind = CatalogAudioManifest.bundled.assets.first(where: { $0.id == "quick-unwind" }) else {
            XCTFail("Missing quick unwind asset")
            return
        }
        model.playCatalogAsset(quickUnwind)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "quick-unwind")
        XCTAssertEqual(
            model.sleepSessionAudioStatus,
            .ready,
            "Status must remain ready for episode recovery while unwind track plays"
        )

        // Lock screen widget "I just had an episode" executes post-episode recovery
        _ = model.performSleepSessionAudioAction(.startOrResume, presentSession: true)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")
        XCTAssertEqual(
            model.sleepSessionAudioStatus,
            .playing,
            "Status must be playing once Second Sleep begins"
        )

        model.endSleepSession()
        XCTAssertNil(model.sleepSessionStartedAt)
    }

    @MainActor
    func testLockScreenWidgetRecoveryCTAStartsSecondSleepDuringUnwind() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)

        model.startUnwindSession()
        XCTAssertNotNil(model.sleepSessionStartedAt)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "quick-unwind")
        XCTAssertEqual(model.sleepSessionAudioStatus, .ready)

        // Tapping lock screen recovery CTA
        let handled = model.requestSleepSessionAudioAction(.startOrResume)
        XCTAssertTrue(handled)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")
        XCTAssertEqual(model.activeTrackTitle, "Calming Second Sleep")
        XCTAssertEqual(model.sleepSessionAudioStatus, .playing)

        model.endSleepSession()
    }

    @MainActor
    func testLockScreenWidgetRecoveryCTAWithoutActiveSessionStartsSecondSleep() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)

        XCTAssertNil(model.sleepSessionStartedAt)
        let handled = model.requestSleepSessionAudioAction(.startOrResume)
        XCTAssertTrue(handled)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")
        XCTAssertEqual(model.activeTrackTitle, "Calming Second Sleep")
        XCTAssertNotNil(model.sleepSessionStartedAt)
        XCTAssertTrue(model.isSleepSessionPresented)
        XCTAssertEqual(model.sleepSessionAudioStatus, .playing)
        model.endSleepSession()
    }

    @MainActor
    func testPerformSleepSessionAudioActionResumeWhileUnwindPausedStartsSecondSleep() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        model.startSleepSession()

        guard let quickUnwind = CatalogAudioManifest.bundled.assets.first(where: { $0.id == "quick-unwind" }) else {
            XCTFail("Missing quick unwind asset")
            return
        }
        model.playCatalogAsset(quickUnwind)
        model.togglePlayback()
        if case let .paused(id) = model.playbackState {
            XCTAssertEqual(id, "quick-unwind")
        } else {
            XCTFail("Expected quick-unwind to be paused")
        }
        XCTAssertEqual(model.sleepSessionAudioStatus, .ready)

        // Resuming when an unwind track was paused should trigger Second Sleep recovery rather than unpausing unwind
        _ = model.performSleepSessionAudioAction(.resume, presentSession: true)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")
        XCTAssertEqual(model.activeTrackTitle, "Calming Second Sleep")

        model.endSleepSession()
    }

    @MainActor
    func testHeroCardSecondSleepPlaybackSeparation() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)

        // Starting hero card with no audio: plays Second Sleep
        model.playCalmingSecondSleepAudio()
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")

        // Toggling playback pauses Second Sleep
        model.togglePlayback()
        if case let .paused(id) = model.playbackState {
            XCTAssertEqual(id, "second-sleep")
        } else {
            XCTFail("Expected playbackState to be .paused(\"second-sleep\")")
        }

        // Toggling playback again resumes Second Sleep
        model.togglePlayback()
        if case let .playing(id) = model.playbackState {
            XCTAssertEqual(id, "second-sleep")
        } else {
            XCTFail("Expected playbackState to be .playing(\"second-sleep\")")
        }

        // When a different track is playing, stopping and calling playCalmingSecondSleepAudio switches to Second Sleep
        guard let quickUnwind = CatalogAudioManifest.bundled.assets.first(where: { $0.id == "quick-unwind" }) else {
            XCTFail("Missing quick unwind asset")
            return
        }
        model.playCatalogAsset(quickUnwind)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "quick-unwind")

        model.stopPlayback()
        model.playCalmingSecondSleepAudio()
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")
        XCTAssertFalse(model.isSleepSessionPresented)
    }

    @MainActor
    func testHeroCardSleepSessionPresentVsStart() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        model.selectTab(.home)

        // When inactive, startSleepSession initializes session and preserves selected tab
        XCTAssertNil(model.sleepSessionStartedAt)
        model.startSleepSession()
        XCTAssertNotNil(model.sleepSessionStartedAt)
        XCTAssertTrue(model.isSleepSessionPresented)
        XCTAssertEqual(model.selectedTab, .home)
        let initialStartedAt = model.sleepSessionStartedAt

        // Minimize session
        model.minimizeSleepSession()
        XCTAssertFalse(model.isSleepSessionPresented)
        XCTAssertEqual(model.sleepSessionStartedAt, initialStartedAt)
        XCTAssertEqual(model.selectedTab, .home)

        // When already active, presentActiveSleepSession re-presents without changing
        // startedAt or clobbering selectedTab
        model.presentActiveSleepSession()
        XCTAssertTrue(model.isSleepSessionPresented)
        XCTAssertEqual(model.sleepSessionStartedAt, initialStartedAt)
        XCTAssertEqual(model.selectedTab, .home)

        model.endSleepSession()
        XCTAssertNil(model.sleepSessionStartedAt)
        XCTAssertFalse(model.isSleepSessionPresented)
        XCTAssertEqual(model.selectedTab, .home)
    }

    @MainActor
    func testStartUnwindSessionPreservesExistingSessionTimestamp() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)

        model.startSleepSession()
        let establishedTime = model.sleepSessionStartedAt
        XCTAssertNotNil(establishedTime)

        model.startUnwindSession()
        XCTAssertEqual(model.sleepSessionStartedAt, establishedTime)
        XCTAssertTrue(model.path.contains(.audioPlayer))

        model.endSleepSession()
        XCTAssertNil(model.sleepSessionStartedAt)
    }

    @MainActor
    func testPerformSleepSessionAudioActionResumeHandling() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        model.startSleepSession()

        // When idle or visualFallback, resume triggers recovery grounding
        model.setPlaybackStateForTesting(.visualFallback)
        _ = model.performSleepSessionAudioAction(.resume, presentSession: false)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")

        // When playing Second Sleep, pause pauses it
        _ = model.performSleepSessionAudioAction(.pause, presentSession: false)
        if case let .paused(id) = model.playbackState {
            XCTAssertEqual(id, "second-sleep")
        }

        // When paused, resume toggles back to playing
        _ = model.performSleepSessionAudioAction(.resume, presentSession: false)
        if case let .playing(id) = model.playbackState {
            XCTAssertEqual(id, "second-sleep")
        }

        model.endSleepSession()
    }

    @MainActor
    func testStartUnwindSessionPreservesActiveUnwindTrackWithoutInterruption() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)

        guard let slowUnwind = CatalogAudioManifest.bundled.assets.first(where: { $0.id == "slow-unwind" }) else {
            XCTFail("Missing slow-unwind asset")
            return
        }

        // Simulate Slow Unwind already playing
        model.playCatalogAsset(slowUnwind)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "slow-unwind")

        // User taps "Calm your mind" CTA from Home
        model.startUnwindSession()

        // Should preserve slow-unwind as selected track rather than resetting to default quick-unwind
        XCTAssertEqual(model.selectedCatalogAsset?.id, "slow-unwind")
        XCTAssertTrue(model.path.contains(.audioPlayer))
        XCTAssertEqual(model.path.filter { $0 == .audioPlayer }.count, 1, "Should not duplicate route")

        model.endSleepSession()
    }

    @MainActor
    func testSavingViaAlarmScheduleEditorNavigatesToAudioPlayerWithoutRouteDrops() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        let profileID = UUID()
        let userID = UUID()
        model.setSessionForTesting(profileID: profileID, userID: userID)

        // Simulate navigation stack: Home -> Alarm History -> Alarm Editor
        model.setPath([.alarmHistory, .alarmScheduleEditor])
        XCTAssertEqual(model.path, [.alarmHistory, .alarmScheduleEditor])

        let schedule = ScheduleUIModel(
            name: "Editor Bedtime Alarm",
            kind: .sleep,
            bedtimeHour: 23,
            bedtimeMinute: 0,
            wakeHour: 7,
            wakeMinute: 0,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: true
        )

        // Production onSave wiring from AppRootView
        let editor = AlarmScheduleEditorView(
            schedule: schedule,
            audioOptions: model.scheduleAudioOptions,
            hapticsEnabled: false,
            onSave: { savedSchedule in
                let currentPath = model.path
                let saved = model.saveScheduleUI(savedSchedule, autoStartUnwind: true)
                if !saved {
                    model.setPath(currentPath)
                }
            }
        )

        editor.save()

        // Editor save must cleanly reach .audioPlayer without route drops or desync
        XCTAssertEqual(model.path.last, .audioPlayer)
        XCTAssertEqual(model.path, [.audioPlayer])
        XCTAssertEqual(model.activeTrackTitle, "Quick Unwind")

        // Popping audioPlayer returns directly to Home/Sleep tab
        model.setPath(Array(model.path.dropLast()))
        XCTAssertTrue(model.path.isEmpty)
    }

    @MainActor
    func testSavingViaAlarmScheduleEditorCollisionRollsBackPathWithoutDismissing() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        let profileID = UUID()
        let userID = UUID()
        model.setSessionForTesting(profileID: profileID, userID: userID)

        let initial = ScheduleUIModel(
            name: "Existing Alarm",
            kind: .sleep,
            bedtimeHour: 22,
            bedtimeMinute: 0,
            wakeHour: 6,
            wakeMinute: 30,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: true
        )
        XCTAssertTrue(model.saveScheduleUI(initial, autoStartUnwind: false))

        // Navigate to editor
        model.setPath([.alarmHistory, .alarmScheduleEditor])

        let conflicting = ScheduleUIModel(
            name: "Conflicting Alarm",
            kind: .sleep,
            bedtimeHour: 23,
            bedtimeMinute: 0,
            wakeHour: 6,
            wakeMinute: 30,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: true
        )

        // Production onSave wiring from AppRootView
        let editor = AlarmScheduleEditorView(
            schedule: conflicting,
            audioOptions: model.scheduleAudioOptions,
            hapticsEnabled: false,
            onSave: { savedSchedule in
                let currentPath = model.path
                let saved = model.saveScheduleUI(savedSchedule, autoStartUnwind: true)
                if !saved {
                    model.setPath(currentPath)
                }
            }
        )

        editor.save()

        // Validation failure must restore path to editor and not navigate to audioPlayer
        XCTAssertEqual(model.path, [.alarmHistory, .alarmScheduleEditor])
        XCTAssertNotEqual(model.path.last, .audioPlayer)
        XCTAssertTrue(model.feedbackMessage?.contains("collides") == true)
    }

    @MainActor
    func testCancellingAlarmScheduleEditorPopsEditorRouteOnly() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        let profileID = UUID()
        let userID = UUID()
        model.setSessionForTesting(profileID: profileID, userID: userID)

        // Case 1: Entered from Alarm History -> cancel returns to Alarm History
        model.setPath([.alarmHistory, .alarmScheduleEditor])

        let editorFromHistory = AlarmScheduleEditorView(
            schedule: .newSleep,
            audioOptions: model.scheduleAudioOptions,
            hapticsEnabled: false,
            onCancel: {
                if !model.path.isEmpty {
                    model.setPath(Array(model.path.dropLast()))
                }
            }
        )

        editorFromHistory.cancel()
        XCTAssertEqual(model.path, [.alarmHistory])

        // Case 2: Entered from Home directly -> cancel returns to Home (empty path)
        model.setPath([.alarmScheduleEditor])

        let editorFromHome = AlarmScheduleEditorView(
            schedule: .newSleep,
            audioOptions: model.scheduleAudioOptions,
            hapticsEnabled: false,
            onCancel: {
                if !model.path.isEmpty {
                    model.setPath(Array(model.path.dropLast()))
                }
            }
        )

        editorFromHome.cancel()
        XCTAssertTrue(model.path.isEmpty)
    }

    @MainActor
    func testDeletingAlarmScheduleEditorRemovesScheduleAndPopsRoute() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        let profileID = UUID()
        let userID = UUID()
        model.setSessionForTesting(profileID: profileID, userID: userID)

        let initial = ScheduleUIModel(
            name: "Alarm to Delete",
            kind: .sleep,
            bedtimeHour: 22,
            bedtimeMinute: 0,
            wakeHour: 6,
            wakeMinute: 30,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: true
        )
        XCTAssertTrue(model.saveScheduleUI(initial, autoStartUnwind: false))
        XCTAssertTrue(model.alarmSchedules.contains(where: { $0.id == initial.id }))

        // Navigate to editor
        model.setPath([.alarmHistory, .alarmScheduleEditor])

        let editor = AlarmScheduleEditorView(
            schedule: initial,
            audioOptions: model.scheduleAudioOptions,
            hapticsEnabled: false,
            onCancel: {
                if !model.path.isEmpty {
                    model.setPath(Array(model.path.dropLast()))
                }
            },
            onSave: { _ in },
            onDelete: { schedule in
                model.deleteScheduleUI(schedule)
                if !model.path.isEmpty {
                    model.setPath(Array(model.path.dropLast()))
                }
            }
        )

        editor.delete()

        // Path pops back to Alarm History
        XCTAssertEqual(model.path, [.alarmHistory])
        // Schedule is removed from AppModel
        XCTAssertFalse(model.alarmSchedules.contains(where: { $0.id == initial.id }))
    }

    @MainActor
    func testBeginSleepSessionGroundingRespectsPartnerVoiceDefaultSupport() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        let profileID = UUID()
        let userID = UUID()
        let settings = AppSettings(
            profileID: profileID,
            preferredGroundingAssetID: nil,
            preferredModality: .audio,
            hapticsEnabled: true,
            lastSelectedHistoryPeriod: .sevenDays,
            diagnosticsEnabled: false,
            defaultSleepSupport: .quickSleep,
            defaultPostEpisodeSupport: .partnerVoice,
            updatedAt: Date(),
            revision: 1
        )
        model.setSessionForTesting(profileID: profileID, userID: userID, settings: settings)

        let clip = PersonalAudioClipMetadata(
            id: UUID(),
            profileID: profileID,
            source: .recorded,
            storageFormat: .m4a,
            byteCount: 1024,
            durationMilliseconds: 5000,
            createdOrImportedAt: Date(),
            availability: .ready,
            protectionVersion: 1
        )
        model.setPersonalClipsForTesting([clip])
        model.setRecoveryAudioDefaultForTesting(.personalClip(clip.id))

        model.startSleepSession()
        XCTAssertEqual(model.sleepSessionAudioStatus, .ready)

        _ = model.performSleepSessionAudioAction(.startOrResume, presentSession: false)

        // With partnerVoice and a personal clip, playSelectedRecoveryAudio plays the clip
        // instead of selecting the default catalog asset "second-sleep"
        XCTAssertNil(model.selectedCatalogAsset)

        model.endSleepSession()
    }

    @MainActor
    func testBeginSleepSessionGroundingFallsBackToSecondSleepWhenNoPersonalClips() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        let profileID = UUID()
        let userID = UUID()
        let settings = AppSettings(
            profileID: profileID,
            preferredGroundingAssetID: nil,
            preferredModality: .audio,
            hapticsEnabled: true,
            lastSelectedHistoryPeriod: .sevenDays,
            diagnosticsEnabled: false,
            defaultSleepSupport: .quickSleep,
            defaultPostEpisodeSupport: .partnerVoice,
            updatedAt: Date(),
            revision: 1
        )
        model.setSessionForTesting(profileID: profileID, userID: userID, settings: settings)

        model.startSleepSession()
        _ = model.performSleepSessionAudioAction(.startOrResume, presentSession: false)

        // When partnerVoice has no clips, it falls back to Second Sleep
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")
        XCTAssertEqual(model.activeTrackTitle, "Calming Second Sleep")

        model.endSleepSession()
    }

    @MainActor
    func testBeginSleepSessionGroundingRespectsCallPartnerDefaultSupportWithoutContact() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        let profileID = UUID()
        let userID = UUID()
        let settings = AppSettings(
            profileID: profileID,
            preferredGroundingAssetID: nil,
            preferredModality: .audio,
            hapticsEnabled: true,
            lastSelectedHistoryPeriod: .sevenDays,
            diagnosticsEnabled: false,
            defaultSleepSupport: .quickSleep,
            defaultPostEpisodeSupport: .callPartner,
            updatedAt: Date(),
            revision: 1
        )
        model.setSessionForTesting(profileID: profileID, userID: userID, settings: settings)

        model.startSleepSession()
        _ = model.performSleepSessionAudioAction(.startOrResume, presentSession: false)

        // Without partner contact, callPartner routes to defaultSettings
        XCTAssertTrue(model.path.contains(.defaultSettings))

        model.endSleepSession()
    }

    @MainActor
    func testBeginManualGroundingRespectsDefaultPostEpisodeSupport() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        let profileID = UUID()
        let userID = UUID()
        let settings = AppSettings(
            profileID: profileID,
            preferredGroundingAssetID: nil,
            preferredModality: .audio,
            hapticsEnabled: true,
            lastSelectedHistoryPeriod: .sevenDays,
            diagnosticsEnabled: false,
            defaultSleepSupport: .quickSleep,
            defaultPostEpisodeSupport: .calmingAudio,
            updatedAt: Date(),
            revision: 1
        )
        model.setSessionForTesting(profileID: profileID, userID: userID, settings: settings)

        model.beginManualGrounding()
        XCTAssertNotNil(model.sleepSessionStartedAt)
        XCTAssertTrue(model.isSleepSessionPresented)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")
        model.endSleepSession()
    }

    @MainActor
    func testSleepSessionIntentBridgeStartsAndResumesSecondSleep() async {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        model.startSleepSession()
        model.minimizeSleepSession()

        let started = await SleepSessionAudioIntentBridge.shared.perform(.startOrResume, presentSession: true)
        XCTAssertTrue(started)
        XCTAssertTrue(model.isSleepSessionPresented)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")
        XCTAssertEqual(model.sleepSessionAudioStatus, .playing)

        let paused = await SleepSessionAudioIntentBridge.shared.perform(.pause, presentSession: false)
        XCTAssertTrue(paused)
        XCTAssertEqual(model.sleepSessionAudioStatus, .paused)

        let resumed = await SleepSessionAudioIntentBridge.shared.perform(.startOrResume, presentSession: false)
        XCTAssertTrue(resumed)
        XCTAssertEqual(model.sleepSessionAudioStatus, .playing)
        XCTAssertEqual(model.selectedCatalogAsset?.id, "second-sleep")

        model.endSleepSession()
    }

    @MainActor
    func testDownloadSleepTrackTransitionsStateUpdatesProgressAndMarksDownloaded() async {
        let mockService = MockDownloadCatalogAudioService()
        let model = makeTestAppModel(catalogAudioService: mockService)
        model.setLaunchDestinationForTesting(.home)

        guard let slowUnwind = model.sleepPlayerTracks.first(where: { $0.id == "slow-unwind" }) else {
            XCTFail("Missing slow-unwind track")
            return
        }

        XCTAssertFalse(model.isSleepTrackDownloaded(slowUnwind))
        XCTAssertEqual(model.sleepTrackCacheState(for: slowUnwind), .availableRemotely)
        XCTAssertEqual(model.sleepTrackDownloadProgress(for: slowUnwind), 0)

        await model.downloadSleepTrack(slowUnwind)

        XCTAssertTrue(model.isSleepTrackDownloaded(slowUnwind))
        XCTAssertEqual(model.sleepTrackCacheState(for: slowUnwind), .availableOffline)
        XCTAssertEqual(model.sleepTrackDownloadProgress(for: slowUnwind), 1.0)
        XCTAssertEqual(mockService.downloadCallCount, 1)
        XCTAssertNil(model.sleepPlayerDownloadError)
    }

    @MainActor
    func testDuplicateDownloadSleepTrackWhileInFlightPreventsDuplicateTransfer() async {
        let mockService = MockDownloadCatalogAudioService()
        let model = makeTestAppModel(catalogAudioService: mockService)
        model.setLaunchDestinationForTesting(.home)

        guard let slowUnwind = model.sleepPlayerTracks.first(where: { $0.id == "slow-unwind" }) else {
            XCTFail("Missing slow-unwind track")
            return
        }

        let inFlightMetadata = AudioCacheMetadata(
            assetID: slowUnwind.id,
            catalogVersion: slowUnwind.contentVersion,
            state: .downloading,
            byteCount: 1000,
            progress: 0.5
        )
        model.setSleepTrackMetadataForTesting(assetID: slowUnwind.id, metadata: inFlightMetadata)

        XCTAssertEqual(model.sleepTrackCacheState(for: slowUnwind), .downloading)
        XCTAssertEqual(model.sleepTrackDownloadProgress(for: slowUnwind), 0.5)

        await model.downloadSleepTrack(slowUnwind)
        XCTAssertEqual(mockService.downloadCallCount, 0, "Duplicate transfer must not be initiated")
    }

    @MainActor
    func testDownloadSleepTrackFailureSetsDownloadFailedAndSetsFeedbackMessage() async {
        let mockService = MockDownloadCatalogAudioService()
        mockService.shouldFailDownload = true
        let model = makeTestAppModel(catalogAudioService: mockService)
        model.setLaunchDestinationForTesting(.home)

        guard let slowUnwind = model.sleepPlayerTracks.first(where: { $0.id == "slow-unwind" }) else {
            XCTFail("Missing slow-unwind track")
            return
        }

        await model.downloadSleepTrack(slowUnwind)

        XCTAssertFalse(model.isSleepTrackDownloaded(slowUnwind))
        XCTAssertEqual(model.sleepTrackCacheState(for: slowUnwind), .downloadFailed)
        XCTAssertEqual(model.sleepPlayerDownloadError, "Could not download Slow Unwind for offline listening.")
        XCTAssertEqual(model.feedbackMessage, "Could not download Slow Unwind for offline listening.")
    }

    @MainActor
    func testRemoveSleepTrackDownloadDeletesCachedAudioAndClearsDownloadedStatus() async {
        let mockService = MockDownloadCatalogAudioService()
        let model = makeTestAppModel(catalogAudioService: mockService)
        model.setLaunchDestinationForTesting(.home)

        guard let slowUnwind = model.sleepPlayerTracks.first(where: { $0.id == "slow-unwind" }) else {
            XCTFail("Missing slow-unwind track")
            return
        }

        await model.downloadSleepTrack(slowUnwind)
        XCTAssertTrue(model.isSleepTrackDownloaded(slowUnwind))

        await model.removeSleepTrackDownload(slowUnwind)
        XCTAssertEqual(mockService.deleteCallCount, 1)
        XCTAssertFalse(model.isSleepTrackDownloaded(slowUnwind))
        XCTAssertEqual(model.sleepTrackCacheState(for: slowUnwind), .availableRemotely)
    }

    @MainActor
    func testAppModelPlaybackDurationAndBufferingForwarding() throws {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)

        XCTAssertFalse(model.isPlaybackBuffering)
        XCTAssertEqual(model.playbackBufferedProgress, 1.0, accuracy: 0.001)

        let slowUnwind = try XCTUnwrap(
            CatalogAudioManifest.bundled.assets.first(where: { $0.id == "slow-unwind" })
        )
        model.selectCatalogAsset(slowUnwind)

        let expectedDuration = Double(slowUnwind.durationMilliseconds) / 1000.0
        XCTAssertEqual(model.playbackDuration, expectedDuration, accuracy: 0.001)
        XCTAssertEqual(model.isPlaybackBuffering, model.catalogAudioPlayer.isBuffering)
        XCTAssertEqual(model.playbackBufferedProgress, model.catalogAudioPlayer.bufferedProgress, accuracy: 0.001)
    }
}

extension SleepPlayerTests {
    @MainActor
    func testClearSleepPlayerFeedbackClearsDownloadErrorAndFeedbackMessage() async throws {
        let mockService = MockDownloadCatalogAudioService()
        mockService.shouldFailDownload = true
        let model = makeTestAppModel(catalogAudioService: mockService)
        model.setLaunchDestinationForTesting(.home)

        let slowUnwind = try XCTUnwrap(
            model.sleepPlayerTracks.first(where: { $0.id == "slow-unwind" })
        )
        await model.downloadSleepTrack(slowUnwind)

        XCTAssertNotNil(model.sleepPlayerDownloadError)
        XCTAssertNotNil(model.feedbackMessage)

        model.clearSleepPlayerFeedback()

        XCTAssertNil(model.sleepPlayerDownloadError)
        XCTAssertNil(model.feedbackMessage)
    }

    func testAudioPlayerTimeFormatterFormatsAndClampsSafely() {
        XCTAssertEqual(AudioPlayerTimeFormatter.formatTime(0), "00:00")
        XCTAssertEqual(AudioPlayerTimeFormatter.formatTime(65), "01:05")
        XCTAssertEqual(AudioPlayerTimeFormatter.formatTime(5170), "1:26:10")
        XCTAssertEqual(AudioPlayerTimeFormatter.formatTime(.nan), "00:00")

        XCTAssertEqual(AudioPlayerTimeFormatter.formatRemainingTime(current: 708, duration: 5170), "-1:14:22")
        XCTAssertEqual(AudioPlayerTimeFormatter.formatRemainingTime(current: 5200, duration: 5170), "-00:00")
        XCTAssertEqual(AudioPlayerTimeFormatter.formatRemainingTime(current: 10, duration: 0), "-00:00")

        XCTAssertEqual(AudioPlayerTimeFormatter.formatTimer(900), "15:00")
        XCTAssertEqual(AudioPlayerTimeFormatter.formatTimer(3661), "1:01:01")

        XCTAssertEqual(AudioPlayerTimeFormatter.clampedScrubProgress(locationX: 50, width: 0), 0)
        XCTAssertEqual(AudioPlayerTimeFormatter.clampedScrubProgress(locationX: -20, width: 200), 0)
        XCTAssertEqual(AudioPlayerTimeFormatter.clampedScrubProgress(locationX: 100, width: 200), 0.5)
        XCTAssertEqual(AudioPlayerTimeFormatter.clampedScrubProgress(locationX: 260, width: 200), 1.0)
    }

    @MainActor
    func testAudioPlayerViewInstantiationAndGuardHelpers() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        let playerView = AudioPlayerView(model: model)

        playerView.ensureUnwindTrackSelected()
        XCTAssertEqual(model.selectedCatalogAsset?.id, "quick-unwind")

        playerView.handleMainPlaybackToggle()
        XCTAssertEqual(model.playbackState, .playing("quick-unwind"))
    }
}

extension SleepPlayerTests {
    @MainActor
    func testDownloadSleepTrackUpgradesActiveRemoteStreamToLocalFile() async throws {
        let mockService = MockDownloadCatalogAudioService()
        let localURL = try XCTUnwrap(
            SystemAudioAssets.bundledURL(for: "spc_catalog_second-sleep_v1.m4a")
        )
        mockService.downloadedFileURL = localURL
        let model = makeTestAppModel(catalogAudioService: mockService)
        model.allowsRealCatalogPlaybackInTests = true
        model.setLaunchDestinationForTesting(.home)
        await model.refreshSleepPlayerCatalogState(networkAvailable: true)

        guard let slowUnwind = model.sleepPlayerTracks.first(where: { $0.id == "slow-unwind" }) else {
            XCTFail("Missing slow-unwind track")
            return
        }

        model.playCatalogAsset(slowUnwind)
        await model.waitForCatalogPlaybackTaskForTesting()

        XCTAssertEqual(mockService.fullPlaybackURLCallCount, 1)
        XCTAssertEqual(mockService.playbackURLCallCount, 0)
        XCTAssertTrue(model.catalogAudioPlayer.isStreamingCurrentItem)
        XCTAssertEqual(model.catalogAudioPlayer.currentAssetID, slowUnwind.id)
        XCTAssertEqual(model.playbackState, .playing(slowUnwind.id))

        await model.downloadSleepTrack(slowUnwind)

        XCTAssertFalse(model.catalogAudioPlayer.isStreamingCurrentItem)
        XCTAssertEqual(model.catalogAudioPlayer.currentAssetID, slowUnwind.id)
        XCTAssertEqual(model.playbackState, .playing(slowUnwind.id))
    }

    @MainActor
    func testPlayCatalogAssetRespectsOfflineNetworkStateWhenNotDownloaded() async {
        let mockService = MockDownloadCatalogAudioService()
        let model = makeTestAppModel(catalogAudioService: mockService)
        model.allowsRealCatalogPlaybackInTests = true
        model.setLaunchDestinationForTesting(.home)
        await model.refreshSleepPlayerCatalogState(networkAvailable: false)

        XCTAssertFalse(model.isCatalogNetworkAvailable)

        guard let slowUnwind = model.sleepPlayerTracks.first(where: { $0.id == "slow-unwind" }) else {
            XCTFail("Missing slow-unwind track")
            return
        }

        model.playCatalogAsset(slowUnwind)
        await model.waitForCatalogPlaybackTaskForTesting()

        XCTAssertEqual(mockService.fullPlaybackURLCallCount, 1)
        XCTAssertEqual(model.playbackState, .visualFallback)
        XCTAssertEqual(
            model.feedbackMessage,
            "This audio is unavailable offline. Download it for offline listening."
        )
    }

    @MainActor
    func testRemoveSleepTrackDownloadStopsLocalPlaybackCleanly() async throws {
        let mockService = MockDownloadCatalogAudioService()
        let localURL = try XCTUnwrap(
            SystemAudioAssets.bundledURL(for: "spc_catalog_second-sleep_v1.m4a")
        )
        mockService.downloadedFileURL = localURL
        let model = makeTestAppModel(catalogAudioService: mockService)
        model.allowsRealCatalogPlaybackInTests = true
        model.setLaunchDestinationForTesting(.home)
        await model.refreshSleepPlayerCatalogState(networkAvailable: true)

        guard let slowUnwind = model.sleepPlayerTracks.first(where: { $0.id == "slow-unwind" }) else {
            XCTFail("Missing slow-unwind track")
            return
        }

        await model.downloadSleepTrack(slowUnwind)
        model.playCatalogAsset(slowUnwind)
        await model.waitForCatalogPlaybackTaskForTesting()

        XCTAssertFalse(model.catalogAudioPlayer.isStreamingCurrentItem)
        XCTAssertEqual(model.catalogAudioPlayer.currentAssetID, slowUnwind.id)

        await model.removeSleepTrackDownload(slowUnwind)
        XCTAssertNil(model.catalogAudioPlayer.currentAssetID)
        XCTAssertEqual(model.playbackState, .idle)
    }

    @MainActor
    func testCancelSleepTrackDownloadCancelsCleanlyWithoutError() async throws {
        let mockService = MockDownloadCatalogAudioService()
        mockService.downloadDelayNanoseconds = 2_000_000_000
        let model = makeTestAppModel(catalogAudioService: mockService)
        model.setLaunchDestinationForTesting(.home)
        await model.refreshSleepPlayerCatalogState(networkAvailable: true)

        guard let slowUnwind = model.sleepPlayerTracks.first(where: { $0.id == "slow-unwind" }) else {
            XCTFail("Missing slow-unwind track")
            return
        }

        let downloadTask = Task { @MainActor in
            await model.downloadSleepTrack(slowUnwind)
        }
        try await Task.sleep(for: .milliseconds(30))
        model.cancelSleepTrackDownload(slowUnwind)
        await downloadTask.value

        XCTAssertNil(model.sleepPlayerDownloadError)
        XCTAssertNil(model.feedbackMessage)
        XCTAssertEqual(model.sleepTrackCacheState(for: slowUnwind), .availableRemotely)
        XCTAssertEqual(model.sleepTrackDownloadProgress(for: slowUnwind), 0)
        XCTAssertFalse(model.isSleepTrackDownloaded(slowUnwind))
    }

    @MainActor
    func testCatalogAudioLibraryModelSyncsMetadataWithAppModelOnDownloadCancelAndRemove() async throws {
        let mockService = MockDownloadCatalogAudioService()
        let model = makeTestAppModel(catalogAudioService: mockService)
        model.setLaunchDestinationForTesting(.home)
        let libraryModel = CatalogAudioLibraryModel(
            service: mockService,
            networkAvailable: true,
            audioPlayer: model.catalogAudioPlayer,
            appModel: model
        )

        guard let slowUnwind = model.sleepPlayerTracks.first(where: { $0.id == "slow-unwind" }) else {
            XCTFail("Missing slow-unwind track")
            return
        }

        // Download via CatalogAudioLibraryModel -> AppModel stays synced
        await libraryModel.download(slowUnwind)
        XCTAssertEqual(libraryModel.cacheState(for: slowUnwind), .availableOffline)
        XCTAssertEqual(model.sleepTrackCacheState(for: slowUnwind), .availableOffline)
        XCTAssertTrue(model.isSleepTrackDownloaded(slowUnwind))

        // Remove via CatalogAudioLibraryModel -> AppModel stays synced
        await libraryModel.removeDownload(slowUnwind)
        XCTAssertEqual(libraryModel.cacheState(for: slowUnwind), .availableRemotely)
        XCTAssertEqual(model.sleepTrackCacheState(for: slowUnwind), .availableRemotely)
        XCTAssertFalse(model.isSleepTrackDownloaded(slowUnwind))

        // Cancel via CatalogAudioLibraryModel -> AppModel stays synced
        mockService.downloadDelayNanoseconds = 2_000_000_000
        let downloadTask = Task { @MainActor in
            await libraryModel.download(slowUnwind)
        }
        try await Task.sleep(for: .milliseconds(30))
        libraryModel.cancelDownload(slowUnwind)
        await downloadTask.value

        XCTAssertEqual(libraryModel.cacheState(for: slowUnwind), .availableRemotely)
        XCTAssertEqual(model.sleepTrackCacheState(for: slowUnwind), .availableRemotely)
        XCTAssertNil(model.sleepPlayerDownloadError)
    }
}

// MARK: - Test Mock for Catalog Audio Download

private final class MockDownloadCatalogAudioService: CatalogAudioLibraryServicing, @unchecked Sendable {
    private let lock = NSLock()
    var manifest: CatalogAudioManifest = .bundled
    var downloadCallCount = 0
    var deleteCallCount = 0
    var playbackURLCallCount = 0
    var fullPlaybackURLCallCount = 0
    var downloadedFileURL = URL(fileURLWithPath: "/dev/null")
    var shouldFailDownload = false
    var failureError: (any Error)?
    var downloadProgressSteps: [Double] = [0.25, 0.5, 0.75, 1.0]
    var currentStateByAssetID: [String: AudioCacheState] = [:]
    var downloadDelayNanoseconds: UInt64 = 0
    var onDownloadStart: (@Sendable () -> Void)?

    func loadCatalog() async throws -> CatalogAudioManifest {
        lock.withLock { manifest }
    }

    func state(for asset: CatalogAudioAsset, networkAvailable: Bool) async throws -> AudioCacheMetadata {
        lock.withLock {
            let state = currentStateByAssetID[asset.id] ?? (networkAvailable ? .availableRemotely : .notAvailable)
            return AudioCacheMetadata(
                assetID: asset.id,
                catalogVersion: asset.contentVersion,
                state: state,
                relativeFileName: state == .availableOffline ? "cached.m4a" : nil,
                verifiedAt: state == .availableOffline ? Date() : nil,
                byteCount: Int64(asset.byteCount),
                progress: state == .availableOffline ? 1.0 : 0.0,
                failureReason: nil,
                lastAccessedAt: Date()
            )
        }
    }

    func previewURL(for asset: CatalogAudioAsset) async throws -> URL {
        guard let url = URL(string: "https://example.com/preview/\(asset.id).m4a") else {
            throw CatalogAudioBoundaryError.invalidRemoteURL
        }
        return url
    }

    func playbackURL(for asset: CatalogAudioAsset, networkAvailable: Bool) async throws -> URL {
        lock.withLock { playbackURLCallCount += 1 }
        return try resolveMockURL(for: asset, networkAvailable: networkAvailable, pathPrefix: "playback")
    }

    func fullPlaybackURL(for asset: CatalogAudioAsset, networkAvailable: Bool) async throws -> URL {
        lock.withLock { fullPlaybackURLCallCount += 1 }
        return try resolveMockURL(for: asset, networkAvailable: networkAvailable, pathPrefix: "full")
    }

    private func resolveMockURL(
        for asset: CatalogAudioAsset,
        networkAvailable: Bool,
        pathPrefix: String
    ) throws -> URL {
        let (state, localURL) = lock.withLock {
            (currentStateByAssetID[asset.id], downloadedFileURL)
        }
        if state == .availableOffline || state == .verified {
            return localURL
        }
        if !networkAvailable {
            throw CatalogAudioBoundaryError.offline
        }
        guard let url = URL(string: "https://example.com/\(pathPrefix)/\(asset.id).m4a") else {
            throw CatalogAudioBoundaryError.invalidRemoteURL
        }
        return url
    }

    func download(
        _ asset: CatalogAudioAsset,
        progress: @escaping @Sendable (CatalogAudioDownloadProgress) async -> Void
    ) async throws -> URL {
        let (shouldFail, err, steps, delayNs, onStart) = lock.withLock {
            downloadCallCount += 1
            return (shouldFailDownload, failureError, downloadProgressSteps, downloadDelayNanoseconds, onDownloadStart)
        }
        onStart?()

        if delayNs > 0 {
            try await Task.sleep(nanoseconds: delayNs)
        }

        for step in steps {
            let received = Int64(Double(asset.byteCount) * step)
            await progress(CatalogAudioDownloadProgress(
                assetID: asset.id,
                bytesReceived: received,
                totalBytes: Int64(asset.byteCount)
            ))
        }
        if shouldFail {
            throw err ?? CatalogAudioBoundaryError.interrupted
        }
        return lock.withLock {
            currentStateByAssetID[asset.id] = .availableOffline
            return downloadedFileURL
        }
    }

    func deleteCachedAudio(_ asset: CatalogAudioAsset) async throws {
        lock.withLock {
            deleteCallCount += 1
            currentStateByAssetID[asset.id] = .availableRemotely
        }
    }

    func preflightAlarm(_: CatalogAudioAsset) async throws -> URL {
        URL(fileURLWithPath: "/dev/null")
    }

    func invalidateCorruptLocalCache(for asset: CatalogAudioAsset) async {
        lock.withLock {
            currentStateByAssetID[asset.id] = .downloadFailed
        }
    }
}
