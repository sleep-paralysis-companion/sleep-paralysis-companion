import Darwin
import Foundation
@testable import SleepParalysisCompanion

@MainActor
final class Auth35ExportFixture: Auth35ExportIO {
    enum Fault { case refused, retained, lostReply }
    var fault: Fault?
    var now = Phase1BFixture.now
    private(set) var removals = 0
    var clock: any Phase1BClock {
        FixedClock(value: now)
    }

    func identifier(_ request: UUID) -> any IdentifierGenerating {
        FixedIdentifierGenerator(value: request)
    }

    func unlinkOwned(_ file: URL) throws {
        if fault == .refused {
            throw Auth34Failure.interrupted
        }
        if fault == .retained {
            return
        }
        guard unlink(file.path) == 0 else { throw Auth34Failure.locked }
        removals += 1
        if fault == .lostReply {
            throw Auth34Failure.interrupted
        }
    }

    /// Actual owner-bound check-in IDs, notes and revisions. Other required
    /// projection fields are inert synthetic values for this reduced snapshot.
    func projection(_ snapshot: Auth34Snapshot) throws -> LocalExportSnapshot {
        let entries = snapshot.checkIns.map { id, entry in
            SubmittedCheckIn(
                id: id,
                profileID: snapshot.binding.profile,
                reportedForLocalDate: "2026-07-27",
                reportedTimezoneID: "UTC",
                occurrence: .yes,
                perceivedIntensity: nil,
                presentState: nil,
                spcOutcome: nil,
                postEpisodeSupport: nil,
                sleepHelpOutcome: nil,
                note: entry.note,
                createdAt: Phase1BFixture.now,
                updatedAt: Phase1BFixture.now,
                revision: entry.revision,
                deletedAt: nil
            )
        }
        return LocalExportSnapshot(
            appVersion: "test",
            profileCreatedAt: Phase1BFixture.now,
            policyVersions: [:],
            settings: Phase1BFixture.settings(),
            alarm: nil,
            checkIns: entries,
            persona: nil,
            scope: .localOnly
        )
    }
}
