import Foundation
import Supabase
import XCTest

final class Auth34CredentialTests: XCTestCase {
    @MainActor
    func testIndependentSlotFailuresAndStaleRetirement() throws {
        let owner = Auth32Principal(project: UUID(), subject: UUID())
        let session = try Auth34SDKFixture.session(subject: owner.subject, generation: UUID())
        let stamp = Auth34Stamp(principal: owner, provider: .google, generation: UUID())
        let pair = Auth34Pair(stamp: stamp, session: session)
        for fault in [
            Auth34SlotFixture.Fault.readSDK,
            .readIdentity,
            .writeSDK,
            .dropSDK,
            .writeIdentity,
            .dropIdentity,
        ] {
            let slots = Auth34SlotFixture()
            slots.fault = fault
            XCTAssertThrowsError(try {
                try slots.installSDK(pair)
                try slots.accept(pair)
            }())
            slots.fault = nil
            XCTAssertThrowsError(try slots.verified(stamp).user.id == stamp.principal.subject)
        }
        for fault in [Auth34SlotFixture.Fault.deleteSDK, .deleteIdentity, .keepSDK, .keepIdentity] {
            let slots = Auth34SlotFixture()
            try slots.installSDK(pair)
            try slots.accept(pair)
            slots.fault = fault
            XCTAssertThrowsError(try {
                try slots.retireSDK(stamp)
                try slots.retireIdentity(stamp)
            }())
            slots.fault = nil
            try slots.retireSDK(stamp)
            try slots.retireIdentity(stamp)
            let next = Auth34Stamp(principal: owner, provider: .google, generation: UUID())
            let replacement = Auth34Pair(stamp: next, session: session)
            try slots.installSDK(replacement)
            try slots.accept(replacement)
            XCTAssertThrowsError(try slots.retireSDK(stamp))
            XCTAssertThrowsError(try slots.retireIdentity(stamp))
            XCTAssertTrue(try slots.verified(next) == session)
        }
    }

    @MainActor
    func testDistinctProtectedOutcomesAndSubstitutedPair() throws {
        let owner = Auth32Principal(project: UUID(), subject: UUID())
        let stamp = Auth34Stamp(principal: owner, provider: .google, generation: UUID())
        let session = try Auth34SDKFixture.session(subject: owner.subject, generation: UUID())
        let slots = Auth34SlotFixture()
        func expect(_ failure: Auth34Failure) {
            XCTAssertThrowsError(try slots.verified(stamp).user.id == stamp.principal.subject) {
                XCTAssertTrue($0 as? Auth34Failure == failure)
            }
        }
        expect(.missing)
        slots.locked = true
        expect(.locked)
        slots.locked = false
        slots.corrupt = true
        expect(.corrupt)
        slots.corrupt = false
        let pair = Auth34Pair(stamp: stamp, session: session)
        try slots.installSDK(pair)
        try slots.accept(pair)
        slots.sdk = try Auth34Pair(
            stamp: stamp,
            session: Auth34SDKFixture.session(subject: owner.subject, generation: UUID())
        )
        expect(.conflict)
    }
}
