import Foundation
@testable import SleepParalysisCompanion
import Synchronization

/// Owner-fenced analytics buffer and sink for the isolated installation.
/// Events are queued under their exact `(root, store, generation, operation)` token
/// and never re-tagged to a successor or flushed across a sealed boundary.
final class Auth44Analytics: UsageAnalyticsRecording, Sendable {
    struct QueuedEvent: Equatable, Sendable {
        let owner: Auth42Owner
        let subject: UUID
        let event: UsageAnalyticsEvent
        let parameters: [String: String]
    }

    struct DeliveredEvent: Equatable, Sendable {
        let subject: UUID
        let owner: Auth42Owner
        let event: UsageAnalyticsEvent
        let parameters: [String: String]
    }

    private struct State: Sendable {
        var active: (owner: Auth42Owner, subject: UUID)?
        var identifiedHistory: [UUID?] = []
        var queue: [QueuedEvent] = []
        var delivered: [DeliveredEvent] = []
        var discardedCount = 0
    }

    private let state = Mutex<State>(State())

    var currentSubject: UUID? {
        state.withLock { $0.active?.subject }
    }

    var history: [UUID?] {
        state.withLock { $0.identifiedHistory }
    }

    var pending: [QueuedEvent] {
        state.withLock { $0.queue }
    }

    var sent: [DeliveredEvent] {
        state.withLock { $0.delivered }
    }

    var discarded: Int {
        state.withLock { $0.discardedCount }
    }

    func activate(_ owner: Auth42Owner, subject: UUID) {
        state.withLock {
            guard $0.active == nil else { return }
            $0.active = (owner, subject)
            $0.identifiedHistory.append(subject)
        }
    }

    func seal(_ owner: Auth42Owner) {
        state.withLock {
            guard $0.active?.owner == owner else { return }
            $0.active = nil
            $0.identifiedHistory.append(nil)
            $0.discardedCount += $0.queue.count(where: { $0.owner == owner })
            $0.queue.removeAll { $0.owner == owner }
        }
    }

    func identify(userID: UUID?) {
        state.withLock { $0.identifiedHistory.append(userID) }
    }

    func track(_ event: UsageAnalyticsEvent, parameters: [String: String]) {
        state.withLock {
            guard let active = $0.active else {
                $0.discardedCount += 1
                return
            }
            $0.queue.append(
                QueuedEvent(
                    owner: active.owner,
                    subject: active.subject,
                    event: event,
                    parameters: parameters
                )
            )
        }
    }

    @discardableResult
    func enqueue(
        _ event: UsageAnalyticsEvent,
        parameters: [String: String] = [:],
        owner: Auth42Owner,
        subject: UUID
    ) -> Bool {
        state.withLock {
            guard let active = $0.active, active.owner == owner, active.subject == subject else {
                $0.discardedCount += 1
                return false
            }
            $0.queue.append(QueuedEvent(owner: owner, subject: subject, event: event, parameters: parameters))
            return true
        }
    }

    @discardableResult
    func flush(owner: Auth42Owner) -> Int {
        state.withLock {
            guard let active = $0.active, active.owner == owner else {
                let dropped = $0.queue.count(where: { $0.owner == owner })
                $0.discardedCount += dropped
                $0.queue.removeAll { $0.owner == owner }
                return 0
            }
            var count = 0
            for item in $0.queue {
                if item.owner == owner, item.subject == active.subject {
                    $0.delivered.append(
                        DeliveredEvent(
                            subject: item.subject,
                            owner: item.owner,
                            event: item.event,
                            parameters: item.parameters
                        )
                    )
                    count += 1
                } else {
                    $0.discardedCount += 1
                }
            }
            $0.queue.removeAll()
            return count
        }
    }
}

/// Owner-scoped preferences for the isolated installation.
/// Keyed by `(root, store)` so colliding `profileID` values never cross owners.
@MainActor
final class Auth44Preferences {
    typealias Key = Auth42Schedules.StoreKey

    private var onboardingPaywallShown: [Key: Bool] = [:]
    private var active: Auth42Owner?

    private func key(_ owner: Auth42Owner) -> Key {
        Key(root: owner.root, store: owner.store)
    }

    func open(_ owner: Auth42Owner) {
        active = owner
    }

    func seal(_ owner: Auth42Owner) {
        if active == owner {
            active = nil
        }
    }

    func purge(_ owner: Auth42Owner) {
        onboardingPaywallShown.removeValue(forKey: key(owner))
    }

    func apply(_ command: InstallationPreferenceCommand, owner: Auth42Owner) -> Bool {
        guard active == owner else { return false }
        let storeKey = key(owner)
        switch command {
        case .hasShownOnboardingPaywall:
            return onboardingPaywallShown[storeKey] ?? false
        case .markOnboardingPaywallShown:
            onboardingPaywallShown[storeKey] = true
            return true
        case .clearOnboardingPaywallShown:
            onboardingPaywallShown.removeValue(forKey: storeKey)
            return true
        }
    }

    func storedPaywallFlag(root: UUID, store: UInt64) -> Bool {
        onboardingPaywallShown[Key(root: root, store: store)] ?? false
    }
}
