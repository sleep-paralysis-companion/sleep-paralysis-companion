import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

struct Auth32Fixture: Sendable {
    private let first: Auth3Site
    private let second: Auth3Site
    private let project = UUID()
    let parent: URL

    init(_ test: XCTestCase) throws {
        let space = try Auth3Space(test)
        first = space.first
        second = space.second
        parent = first.root.deletingLastPathComponent()
        try Auth32Files.protect(parent, as: .complete)
    }

    func site(_ owner: Auth3Owner) -> Auth3Site {
        owner == .alpha ? first : second
    }

    func principal(_ owner: Auth3Owner) -> Auth32Principal {
        Auth32Principal(project: project, subject: owner.subject)
    }

    func grant(_ owner: Auth3Owner) -> Auth32Grant {
        Auth32Grant(verified: [principal(owner)])
    }

    func seed() async throws {
        let registry = try Auth32Registry(parent: parent)
        for owner in [Auth3Owner.alpha, .beta] {
            try await prepare(owner)
            try register(owner, in: registry)
        }
    }

    func prepare(_ owner: Auth3Owner) async throws {
        let location = site(owner)
        try location.requireFresh()
        try Auth32Files.protect(location.root, as: Auth32Files.owner)
        try Data().write(to: location.url, options: .withoutOverwriting)
        try Auth32Files.protect(location.url, as: Auth32Files.owner)
        let store = try LocalDatabase(path: location.url.path)
        let pool = await store.pool
        defer { XCTAssertNoThrow(try pool.close()) }
        try await owner.seed(store, site: location)
        try Auth32Files.protect(location.marker, as: Auth32Files.owner)
        try (principal(owner).seal(root: location.root.lastPathComponent) + owner.marker).write(to: location.marker)
        try Auth32Files.protect(location.marker, as: Auth32Files.owner)
        try await freezeRequest(store, owner)
    }

    private func freezeRequest(_ store: LocalDatabase, _ owner: Auth3Owner) async throws {
        let settings = Phase1BFixture.settings(revision: owner == .alpha ? 2 : 3)
        let operation = SynchronizationOperation(
            id: Auth3Owner.scheduleID,
            profileID: settings.profileID,
            entityType: .settings,
            entityID: settings.profileID,
            operation: .upsert,
            idempotencyKey: Auth3Owner.clipID,
            baseRevision: 0,
            localRevision: settings.revision,
            state: .authRequired,
            attemptCount: 1,
            nextAttemptAt: nil,
            lastErrorCategory: .authentication,
            createdAt: Phase1BFixture.now,
            updatedAt: Phase1BFixture.now
        )
        try await store.enqueue(operation)
        let payload = RemoteSettingsDTO(
            id: settings.profileID,
            ownerUserID: owner.subject,
            preferredGroundingAssetID: nil,
            preferredModality: settings.preferredModality.rawValue,
            hapticsEnabled: owner == .beta,
            defaultSleepSupport: settings.defaultSleepSupport.rawValue,
            defaultPostEpisodeSupport: settings.defaultPostEpisodeSupport.rawValue,
            revision: settings.revision
        )
        _ = try await store.settingsRequestSnapshot(operation: operation, owner: owner.subject, payload: payload)
    }

    func register(_ owner: Auth3Owner, in registry: Auth32Registry) throws {
        let root = try XCTUnwrap(UUID(uuidString: site(owner).root.lastPathComponent))
        try registry.provision(principal(owner), root: root, profile: Phase1BFixture.profileID)
    }

    func observe(_ owner: Auth3Owner) throws -> Auth3Observation {
        let location = site(owner)
        try location.requireExisting()
        var configuration = Configuration()
        configuration.readonly = true
        let reader = try DatabaseQueue(path: location.url.path, configuration: configuration)
        defer { XCTAssertNoThrow(try reader.close()) }
        return try Auth3Observation.read(reader, site: location)
    }
}
