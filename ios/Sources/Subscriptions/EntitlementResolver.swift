import Foundation

/// Resolves verified StoreKit evidence without depending on the local StoreKit environment.
nonisolated enum EntitlementResolver {
    enum Renewal: Equatable {
        case subscribed(willRenew: Bool, renewalDate: Date?)
        case grace(willRenew: Bool, expiration: Date?)
        case billingRetry
        case expired
        case revoked
        /// Only a verified member of Transaction.currentEntitlements may use this fallback.
        case unavailable
    }

    struct Source {
        let tier: SubscriptionProductTier
        let transactionID: UInt64
        let purchaseDate: Date
        let originalPurchaseDate: Date
        let paidPeriodExpiration: Date?
        let isIntroductoryTrial: Bool
        let isRevoked: Bool
        let renewal: Renewal
    }

    static func resolve(_ sources: [Source], now: Date) -> SubscriptionEntitlementStatus {
        var lifetime: LifetimeOwnership?
        var recurring: RecurringOwnership?
        var observedRevocation = false

        for source in sources {
            if source.isRevoked || source.renewal == .revoked {
                observedRevocation = true
                continue
            }
            if source.tier.isLifetime {
                if let lifetime,
                   (lifetime.purchaseDate, lifetime.transactionID ?? 0) >= (source.purchaseDate, source.transactionID)
                {
                    continue
                }
                lifetime = LifetimeOwnership(purchaseDate: source.purchaseDate, transactionID: source.transactionID)
            } else if let candidate = recurringOwnership(from: source, now: now),
                      recurring.map({ prefers(candidate, over: $0) }) ?? true
            {
                recurring = candidate
            }
        }
        return SubscriptionEntitlementStatus(lifetime: lifetime, recurring: recurring, revoked: observedRevocation)
    }

    private static func recurringOwnership(from source: Source, now: Date) -> RecurringOwnership? {
        let period: RecurringOwnership.Period
        let willRenew: Bool?
        var graceExpiration: Date?
        var nextRenewal: Date?
        switch source.renewal {
        case let .subscribed(autoRenew, renewalDate):
            guard source.paidPeriodExpiration.map({ $0 > now }) ?? true else { return nil }
            period = .subscribed
            willRenew = autoRenew
            if autoRenew, let renewalDate, renewalDate > now {
                nextRenewal = renewalDate
            }
        case let .grace(autoRenew, expiration):
            guard expiration.map({ $0 > now }) ?? true else { return nil }
            period = .grace
            willRenew = autoRenew
            graceExpiration = expiration
        case .unavailable:
            period = source.paidPeriodExpiration.map { $0 > now } == true ? .subscribed : .unknown
            willRenew = nil
        case .billingRetry, .expired, .revoked:
            return nil
        }
        return RecurringOwnership(
            tier: source.tier,
            period: period,
            paidPeriodExpiration: source.paidPeriodExpiration,
            gracePeriodExpiration: graceExpiration,
            nextRenewalDate: nextRenewal,
            willAutoRenew: willRenew,
            isInTrial: period == .subscribed && source.isIntroductoryTrial,
            originalPurchaseDate: source.originalPurchaseDate,
            transactionID: source.transactionID
        )
    }

    private static func prefers(_ candidate: RecurringOwnership, over current: RecurringOwnership) -> Bool {
        if candidate.tier != current.tier {
            return candidate.tier.sortOrder > current.tier.sortOrder
        }
        if candidate.period != current.period {
            return periodRank(candidate.period) > periodRank(current.period)
        }
        return (candidate.accessExpiration ?? .distantPast, candidate.transactionID ?? 0)
            > (current.accessExpiration ?? .distantPast, current.transactionID ?? 0)
    }

    private static func periodRank(_ period: RecurringOwnership.Period) -> Int {
        switch period {
        case .subscribed: 2
        case .grace: 1
        case .unknown: 0
        }
    }
}
