import Foundation
@testable import SleepParalysisCompanion
import XCTest

@MainActor
final class Auth43AudioTests: XCTestCase {
    private func owner() -> Auth42Owner {
        Auth42Owner(root: UUID(), store: 1, generation: UUID(), operation: UUID())
    }

    func testCollidingIDsRemainIsolatedInBothDirections() throws {
        for reverse in [false, true] {
            let audio = Auth43Audio()
            let first = owner()
            let second = owner()
            let outgoing = reverse ? second : first
            let incoming = reverse ? first : second
            let id = UUID()
            let bytesA = Data([1, 2, 3, 4])
            let bytesB = Data([5, 6, 7, 8])
            audio.activate(outgoing)
            try audio.importClip(bytesA, id: id, owner: outgoing)
            try audio.download(bytesA, id: "same", owner: outgoing)
            try audio.saveArtwork(bytesA, id: "same", owner: outgoing)
            try audio.prepare(id, owner: outgoing)
            XCTAssertTrue(try audio.preparedBytes(id, owner: outgoing) == bytesA)
            let old = try audio.prepareExport(id, owner: outgoing)
            let oldPlayer = try audio.play(id, owner: outgoing)
            XCTAssertTrue(audio.deliver(old, owner: outgoing) == bytesA)
            audio.seal(outgoing)
            try audio.retire(outgoing)
            audio.activate(incoming)
            try audio.importClip(bytesB, id: id, owner: incoming)
            try audio.download(bytesB, id: "same", owner: incoming)
            try audio.saveArtwork(bytesB, id: "same", owner: incoming)
            try audio.prepare(id, owner: incoming)
            XCTAssertTrue(try audio.preparedBytes(id, owner: incoming) == bytesB)
            XCTAssertTrue(try audio.artworkBytes("same", owner: incoming) == bytesB)
            XCTAssertNil(audio.deliver(old, owner: incoming))
            XCTAssertNil(audio.deliver(oldPlayer, owner: outgoing))
            XCTAssertTrue(try audio.deliver(audio.play(id, owner: incoming), owner: incoming) == bytesB)
            XCTAssertTrue(try audio.deliver(audio.playCatalog("same", owner: incoming), owner: incoming) == bytesB)
            try audio.deleteClip(id, owner: incoming)
            XCTAssertThrowsError(try audio.play(id, owner: incoming))
            audio.seal(incoming)
            try audio.retire(incoming)
            try audio.purge(incoming)
            let nextA = Auth42Owner(root: outgoing.root, store: outgoing.store, generation: UUID(), operation: UUID())
            audio.activate(nextA)
            XCTAssertTrue(try audio.deliver(audio.play(id, owner: nextA), owner: nextA) == bytesA)
            XCTAssertTrue(try audio.deliver(audio.playCatalog("same", owner: nextA), owner: nextA) == bytesA)
            XCTAssertTrue(try audio.preparedBytes(id, owner: nextA) == bytesA)
            XCTAssertTrue(try audio.artworkBytes("same", owner: nextA) == bytesA)
        }
    }

    func testRecordingRequiresVisiblePermissionAndCancelsWhenInactive() throws {
        let audio = Auth43Audio()
        let outgoing = owner()
        audio.activate(outgoing)
        XCTAssertThrowsError(try audio.startRecording(owner: outgoing, permissionGranted: false, visibleAction: true))
        XCTAssertThrowsError(try audio.startRecording(owner: outgoing, permissionGranted: true, visibleAction: false))
        try audio.startRecording(owner: outgoing, permissionGranted: true, visibleAction: true)
        audio.inactive(outgoing)
        XCTAssertThrowsError(try audio.stopRecording(Data([1]), id: UUID(), owner: outgoing))
        try audio.startRecording(owner: outgoing, permissionGranted: true, visibleAction: true)
        let id = UUID()
        try audio.stopRecording(Data([3]), id: id, owner: outgoing)
        let export = try audio.prepareExport(id, owner: outgoing)
        try audio.deleteClip(id, owner: outgoing)
        XCTAssertNil(audio.deliver(export, owner: outgoing))
    }

    func testReplacementAndSameSizeCorruptionRejectOldHandles() throws {
        let audio = Auth43Audio()
        let outgoing = owner()
        let id = UUID()
        audio.activate(outgoing)
        try audio.importClip(Data([1, 2, 3, 4]), id: id, owner: outgoing)
        try audio.download(Data([5, 6, 7, 8]), id: "track", owner: outgoing)
        let first = try audio.play(id, owner: outgoing)
        let second = try audio.playCatalog("track", owner: outgoing)
        XCTAssertNil(audio.deliver(first, owner: outgoing))
        XCTAssertTrue(audio.deliver(second, owner: outgoing) == Data([5, 6, 7, 8]))
        try audio.corruptClipForTest(id, owner: outgoing, bytes: Data([4, 3, 2, 1]))
        XCTAssertThrowsError(try audio.play(id, owner: outgoing))
        XCTAssertThrowsError(try audio.prepare(id, owner: outgoing))
        XCTAssertThrowsError(try audio.prepareExport(id, owner: outgoing))
        XCTAssertTrue(audio.deliver(second, owner: outgoing) == Data([5, 6, 7, 8]))
    }
}
