import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class MorningCheckInMatrixTests: XCTestCase {
    // MARK: - 1. Guest Save Test

    @MainActor
    func testGuestCheckInSaveSucceedsWithoutSupabaseUserID() async throws {
        let (model, profileID) = try await makeSeededAppModel()

        // Configure model as a guest user: profileID is set, userID is nil
        model.setSessionForTesting(profileID: profileID, userID: nil)
        XCTAssertNotNil(model.profileID)
        XCTAssertNil(model.userID)

        var form = MorningCheckInForm()
        form.occurrence = .yes
        form.presentState = .fineNow
        form.spcOutcome = .calmer
        form.postEpisodeSupport = .calmingAudio

        XCTAssertTrue(form.canSubmit)

        let saved = await model.submitCheckIn(form)
        XCTAssertTrue(saved)
        XCTAssertNil(model.feedbackMessage)
        XCTAssertEqual(model.checkIns.count, 1)

        let submitted = try XCTUnwrap(model.checkIns.first)
        XCTAssertEqual(submitted.profileID, profileID)
        XCTAssertEqual(submitted.occurrence, .yes)
        XCTAssertEqual(submitted.presentState, .fineNow)
        XCTAssertEqual(submitted.spcOutcome, .calmer)
        XCTAssertEqual(submitted.postEpisodeSupport, .calmingAudio)
        XCTAssertNil(submitted.sleepHelpOutcome)
        XCTAssertEqual(submitted.revision, 1)

        // Verify guest delete succeeds
        model.deleteCheckIn(submitted)
        await waitForAppModel { model.checkIns.isEmpty }
        XCTAssertEqual(model.checkIns.count, 0)
        XCTAssertNil(model.feedbackMessage)
    }

    // MARK: - 2. Authenticated Save Test

    @MainActor
    func testAuthenticatedCheckInSaveSucceeds() async throws {
        let (model, profileID) = try await makeSeededAppModel()
        let authenticatedUserID = UUID()

        model.setSessionForTesting(profileID: profileID, userID: authenticatedUserID)
        XCTAssertNotNil(model.profileID)
        XCTAssertEqual(model.userID, authenticatedUserID)

        var form = MorningCheckInForm()
        form.occurrence = .no
        form.sleepHelpOutcome = .audioHelped

        XCTAssertTrue(form.canSubmit)

        let saved = await model.submitCheckIn(form)
        XCTAssertTrue(saved)
        XCTAssertNil(model.feedbackMessage)
        XCTAssertEqual(model.checkIns.count, 1)

        let submitted = try XCTUnwrap(model.checkIns.first)
        XCTAssertEqual(submitted.occurrence, .no)
        XCTAssertEqual(submitted.sleepHelpOutcome, .audioHelped)
        XCTAssertNil(submitted.presentState)
        XCTAssertNil(submitted.spcOutcome)
        XCTAssertNil(submitted.postEpisodeSupport)
    }

    // MARK: - 3. NO Episode Path Test (2 Questions)

    @MainActor
    func testNoEpisodePathStepSequenceAndTitles() {
        // Step 1: Episode
        let step1 = MorningCheckInStep.episode
        XCTAssertEqual(step1.progressIndex, 0)
        XCTAssertEqual(step1.progressTitle(for: .no), "QUESTION 1 OF 2")
        XCTAssertEqual(step1.progressTitle(for: nil), "QUESTION 1 OF 4")

        // Step 2: Sleep Help (final question in NO branch)
        let step2 = MorningCheckInStep.sleepHelp
        XCTAssertEqual(step2.progressIndex, 1)
        XCTAssertEqual(step2.progressTitle(for: .no), "QUESTION 2 OF 2")
        XCTAssertEqual(step2.questionTitle, "Did SPC help you fall asleep?")

        // Affirmation
        let affirmationStep = MorningCheckInStep.affirmation(.no)
        XCTAssertNil(affirmationStep.progressTitle(for: .no))
    }

    @MainActor
    func testNoEpisodeSubmissionPreservesOnlyAllowedFields() async throws {
        let (model, profileID) = try await makeSeededAppModel()
        model.setSessionForTesting(profileID: profileID, userID: nil)

        var form = MorningCheckInForm()
        form.occurrence = .no
        form.sleepHelpOutcome = .didNotUseIt
        // Accidental presentState shouldn't leak to submission
        form.presentState = .fineNow

        let saved = await model.submitCheckIn(form)
        XCTAssertTrue(saved)

        let checkIn = try XCTUnwrap(model.checkIns.first)
        XCTAssertEqual(checkIn.occurrence, .no)
        XCTAssertEqual(checkIn.sleepHelpOutcome, .didNotUseIt)
        XCTAssertNil(checkIn.presentState)
        XCTAssertNil(checkIn.spcOutcome)
        XCTAssertNil(checkIn.postEpisodeSupport)
    }

    // MARK: - 4. YES Episode Path Test (4 Questions)

    @MainActor
    func testYesEpisodePathStepSequenceAndTitles() {
        // Step 1: Episode
        let step1 = MorningCheckInStep.episode
        XCTAssertEqual(step1.progressIndex, 0)
        XCTAssertEqual(step1.progressTitle(for: .yes), "QUESTION 1 OF 4")

        // Step 2: Feeling
        let step2 = MorningCheckInStep.feeling
        XCTAssertEqual(step2.progressIndex, 1)
        XCTAssertEqual(step2.progressTitle(for: .yes), "QUESTION 2 OF 4")
        XCTAssertEqual(step2.questionTitle, "How are you feeling now?")

        // Step 3: SPC Outcome
        let step3 = MorningCheckInStep.spcOutcome
        XCTAssertEqual(step3.progressIndex, 2)
        XCTAssertEqual(step3.progressTitle(for: .yes), "QUESTION 3 OF 4")
        XCTAssertEqual(step3.questionTitle, "How did you feel after using\nguided sleep meditation?")

        // Step 4: Post Episode Support
        let step4 = MorningCheckInStep.postEpisodeSupport
        XCTAssertEqual(step4.progressIndex, 3)
        XCTAssertEqual(step4.progressTitle(for: .yes), "QUESTION 4 OF 4")
        XCTAssertEqual(step4.questionTitle, "What did you use after the\nepisode?")

        // Affirmation
        let affirmationStep = MorningCheckInStep.affirmation(.yes)
        XCTAssertNil(affirmationStep.progressTitle(for: .yes))
    }

    @MainActor
    func testYesEpisodeSubmissionPreservesOnlyAllowedFields() async throws {
        let (model, profileID) = try await makeSeededAppModel()
        model.setSessionForTesting(profileID: profileID, userID: nil)

        var form = MorningCheckInForm()
        form.occurrence = .yes
        form.presentState = .stillShaken
        form.spcOutcome = .noDifference
        form.postEpisodeSupport = .partnerCall
        // Accidental sleepHelpOutcome shouldn't leak to submission
        form.sleepHelpOutcome = .audioHelped

        let saved = await model.submitCheckIn(form)
        XCTAssertTrue(saved)

        let checkIn = try XCTUnwrap(model.checkIns.first)
        XCTAssertEqual(checkIn.occurrence, .yes)
        XCTAssertEqual(checkIn.presentState, .stillShaken)
        XCTAssertEqual(checkIn.spcOutcome, .noDifference)
        XCTAssertEqual(checkIn.postEpisodeSupport, .partnerCall)
        XCTAssertNil(checkIn.sleepHelpOutcome)
    }

    // MARK: - 5. Skip Test

    @MainActor
    func testSkipFlowDoesNotSetFeedbackErrorAndTransitionsCleanly() async throws {
        let (model, profileID) = try await makeSeededAppModel()
        model.setSessionForTesting(profileID: profileID, userID: nil)

        // Submitting partial form where user answered YES to episode but skipped subsequent questions
        var form = MorningCheckInForm()
        form.occurrence = .yes
        // presentState, spcOutcome, postEpisodeSupport all skipped (nil)
        XCTAssertTrue(form.canSubmit)

        let saved = await model.submitCheckIn(form)
        XCTAssertTrue(saved)
        XCTAssertNil(model.feedbackMessage)

        let checkIn = try XCTUnwrap(model.checkIns.first)
        XCTAssertEqual(checkIn.occurrence, .yes)
        XCTAssertNil(checkIn.presentState)
        XCTAssertNil(checkIn.spcOutcome)
        XCTAssertNil(checkIn.postEpisodeSupport)
        XCTAssertNil(checkIn.sleepHelpOutcome)

        // Verify clearFeedback removes any residual message
        model.feedbackMessage = "Temporary error"
        model.clearFeedback()
        XCTAssertNil(model.feedbackMessage)

        // Verify completeMorningCheckIn dismisses cleanly
        model.isMorningCheckInPresented = true
        model.completeMorningCheckIn()
        XCTAssertFalse(model.isMorningCheckInPresented)
    }

    // MARK: - 6. Moon Count Test

    @MainActor
    func testComputedMoonStageCount() {
        // NO branch: 2 moons
        XCTAssertEqual(MorningCheckInHeader.totalSteps(for: .sleepHelp, occurrence: .no), 2)
        XCTAssertEqual(MorningCheckInHeader.totalSteps(for: .sleepHelp, occurrence: nil), 2)
        XCTAssertEqual(MorningCheckInHeader.totalSteps(for: .episode, occurrence: .no), 2)

        // YES branch: 4 moons
        XCTAssertEqual(MorningCheckInHeader.totalSteps(for: .episode, occurrence: nil), 4)
        XCTAssertEqual(MorningCheckInHeader.totalSteps(for: .episode, occurrence: .yes), 4)
        XCTAssertEqual(MorningCheckInHeader.totalSteps(for: .feeling, occurrence: .yes), 4)
        XCTAssertEqual(MorningCheckInHeader.totalSteps(for: .spcOutcome, occurrence: .yes), 4)
        XCTAssertEqual(MorningCheckInHeader.totalSteps(for: .postEpisodeSupport, occurrence: .yes), 4)

        // Instance property evaluation
        let headerNo = MorningCheckInHeader(step: .sleepHelp, occurrence: .no)
        XCTAssertEqual(headerNo.totalSteps, 2)

        let headerYes = MorningCheckInHeader(step: .postEpisodeSupport, occurrence: .yes)
        XCTAssertEqual(headerYes.totalSteps, 4)

        let headerInitial = MorningCheckInHeader(step: .episode, occurrence: nil)
        XCTAssertEqual(headerInitial.totalSteps, 4)
    }

    // MARK: - 7. Moon Phase Progression Test

    @MainActor
    func testMoonPhaseProgressionForYesAndNoBranches() {
        // YES branch: 4 questions progressing Crescent -> Half -> Gibbous -> Full
        XCTAssertEqual(MorningCheckInHeader.headerMoonEmoji(for: .episode, occurrence: .yes), "🌙")
        XCTAssertEqual(MorningCheckInHeader.headerMoonEmoji(for: .feeling, occurrence: .yes), "🌓")
        XCTAssertEqual(MorningCheckInHeader.headerMoonEmoji(for: .spcOutcome, occurrence: .yes), "🌔")
        XCTAssertEqual(MorningCheckInHeader.headerMoonEmoji(for: .postEpisodeSupport, occurrence: .yes), "🌕")

        // Crucial requirement: Question 3 (.spcOutcome) is Gibbous, NEVER premature Full Moon
        XCTAssertNotEqual(MorningCheckInHeader.headerMoonEmoji(for: .spcOutcome, occurrence: .yes), "🌕")

        // 4-step phase shapes
        XCTAssertEqual(MorningCheckInHeader.moonPhaseName(index: 0, total: 4), "crescent")
        XCTAssertEqual(MorningCheckInHeader.moonPhaseName(index: 1, total: 4), "half")
        XCTAssertEqual(MorningCheckInHeader.moonPhaseName(index: 2, total: 4), "gibbous")
        XCTAssertEqual(MorningCheckInHeader.moonPhaseName(index: 3, total: 4), "full")

        // NO branch: 2 questions progressing Crescent -> Full
        XCTAssertEqual(MorningCheckInHeader.headerMoonEmoji(for: .episode, occurrence: .no), "🌙")
        XCTAssertEqual(MorningCheckInHeader.headerMoonEmoji(for: .sleepHelp, occurrence: .no), "🌕")

        // 2-step phase shapes
        XCTAssertEqual(MorningCheckInHeader.moonPhaseName(index: 0, total: 2), "crescent")
        XCTAssertEqual(MorningCheckInHeader.moonPhaseName(index: 1, total: 2), "full")
    }

    // MARK: - Test Helpers

    @MainActor
    private func makeSeededAppModel() async throws -> (AppModel, UUID) {
        let namespace = "test-checkin-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        let dbURL = try location.databaseURL()
        let database = try LocalDatabase(path: dbURL.path)

        let profile = Phase1BFixture.profile()
        try await database.createProfile(profile, settings: Phase1BFixture.settings())

        let store = makeTestPhase1Store(namespace: namespace)
        let model = makeTestAppModel(store: store)
        return (model, profile.id)
    }

    @MainActor
    func testSameDaySecondCheckInOppositeBranchPreservesFirstAndOffersEdit() async throws {
        let namespace = "b2-4-dup-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let db = try LocalDatabase(path: location.databaseURL().path)
        let userID = UUID()
        let profile = try await db.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )
        let analytics = SpyUsageAnalyticsRecorder()
        let model = makeTestAppModel(
            store: makeTestPhase1Store(namespace: namespace),
            analytics: analytics
        )
        model.setSessionForTesting(profileID: profile.id, userID: userID)

        // 1. First submission (.yes)
        var yesForm = MorningCheckInForm()
        yesForm.occurrence = .yes
        yesForm.presentState = .stillShaken
        yesForm.spcOutcome = .calmer
        yesForm.postEpisodeSupport = .calmingAudio
        let firstSaved = await model.submitCheckIn(yesForm)
        XCTAssertTrue(firstSaved)
        XCTAssertEqual(model.checkIns.count, 1)
        XCTAssertEqual(analytics.events.filter { $0.event == .dailyCheckInSubmitted }.count, 1)

        // 2. Second submission on same local day (.no) fails without overwriting or tracking analytics
        var noForm = MorningCheckInForm()
        noForm.occurrence = .no
        noForm.sleepHelpOutcome = .audioHelped
        let secondSaved = await model.submitCheckIn(noForm)
        XCTAssertFalse(secondSaved)
        XCTAssertEqual(model.checkIns.count, 1)
        XCTAssertEqual(model.checkIns.first?.occurrence, .yes)
        XCTAssertEqual(model.feedbackMessage, "You already logged a check-in today. Edit today's check-in instead.")
        XCTAssertEqual(analytics.events.filter { $0.event == .dailyCheckInSubmitted }.count, 1)

        // 3. Edit today's record succeeds and preserves uniqueness
        let firstRecord = try XCTUnwrap(model.todayCheckIn)
        let editSaved = await model.submitCheckIn(noForm, editing: firstRecord)
        XCTAssertTrue(editSaved)
        XCTAssertEqual(model.checkIns.count, 1)
        XCTAssertEqual(model.checkIns.first?.id, firstRecord.id)
        XCTAssertEqual(model.checkIns.first?.occurrence, .no)
        XCTAssertEqual(model.checkIns.first?.revision, 2)

        let dbRows = try await db.checkIns(profileID: profile.id)
        XCTAssertEqual(dbRows.count, 1)
        XCTAssertEqual(dbRows.first?.occurrence, .no)
    }

    @MainActor
    func testCheckInWriteFailureVsQueuedSyncAndDateRollover() async throws {
        let namespace = "b2-4-fail-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let dbURL = try location.databaseURL()
        let failingDB = try LocalDatabase(path: dbURL.path, writeFault: FailingLocalWrite())
        let userID = UUID()
        let workingDB = try LocalDatabase(path: dbURL.path)
        let profile = try await workingDB.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )

        // Direct DB write fault leaves check-ins empty
        let faultCheckIn = SubmittedCheckIn(
            id: UUID(),
            profileID: profile.id,
            reportedForLocalDate: "2026-12-14",
            reportedTimezoneID: TimeZone.current.identifier,
            occurrence: .yes,
            perceivedIntensity: nil,
            presentState: .exhausted,
            spcOutcome: nil,
            postEpisodeSupport: nil,
            sleepHelpOutcome: nil,
            note: nil,
            createdAt: Date(),
            updatedAt: Date(),
            revision: 1,
            deletedAt: nil
        )
        do {
            try await failingDB.submitCheckIn(faultCheckIn, draftID: nil)
            XCTFail("Expected FailingLocalWrite to throw")
        } catch {}
        let rowsAfterFault = try await workingDB.checkIns(profileID: profile.id)
        XCTAssertTrue(rowsAfterFault.isEmpty)

        // AppModel.submitCheckIn failure path (unwritable store) preserves answers & emits no analytics
        let badNamespace = "b2-4-bad-\(UUID().uuidString)"
        let badLocation = LocalStoreLocation(namespace: badNamespace)
        let badDBURL = try badLocation.databaseURL()
        let badDir = badDBURL.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: badDir) }
        try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: badDBURL.path, contents: Data("not-sqlite".utf8))
        let failingStore = makeTestPhase1Store(namespace: badNamespace)
        let analytics = SpyUsageAnalyticsRecorder()
        let failingModel = makeTestAppModel(store: failingStore, analytics: analytics)
        failingModel.setSessionForTesting(profileID: profile.id, userID: userID)

        var form = MorningCheckInForm()
        form.occurrence = .yes
        form.presentState = .exhausted
        let failed = await failingModel.submitCheckIn(form)
        XCTAssertFalse(failed)
        XCTAssertTrue(failingModel.checkIns.isEmpty)
        XCTAssertEqual(failingModel.feedbackMessage, "The check-in could not be saved. Your answers remain on screen.")
        XCTAssertFalse(analytics.events.contains { $0.event == .dailyCheckInSubmitted })

        // Retry on working store succeeds locally and queues sync operation
        let workingModel = makeTestAppModel(
            store: makeTestPhase1Store(namespace: namespace),
            analytics: analytics
        )
        workingModel.setSessionForTesting(profileID: profile.id, userID: userID)
        let retried = await workingModel.submitCheckIn(form)
        XCTAssertTrue(retried)
        XCTAssertEqual(workingModel.checkIns.count, 1)
        let ops = try await workingDB.operations(profileID: profile.id)
        XCTAssertTrue(ops.contains { $0.entityType == .checkIn && $0.state == .pending })

        // Date rollover allows a separate check-in on a different local date
        let yesterday = SubmittedCheckIn(
            id: UUID(),
            profileID: profile.id,
            reportedForLocalDate: "2020-01-01",
            reportedTimezoneID: TimeZone.current.identifier,
            occurrence: .no,
            perceivedIntensity: nil,
            presentState: nil,
            spcOutcome: nil,
            postEpisodeSupport: nil,
            sleepHelpOutcome: .audioHelped,
            note: nil,
            createdAt: Date().addingTimeInterval(-86400),
            updatedAt: Date().addingTimeInterval(-86400),
            revision: 1,
            deletedAt: nil
        )
        try await workingDB.submitCheckIn(yesterday, draftID: nil)
        let allRows = try await workingDB.checkIns(profileID: profile.id)
        XCTAssertEqual(allRows.count, 2)
    }
}
