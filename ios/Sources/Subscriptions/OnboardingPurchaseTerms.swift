import Foundation
import StoreKit

nonisolated enum SubscriptionBillingPresentation {
    static func disclosure(for entitlement: SubscriptionEntitlementStatus) -> String {
        entitlement.recurring.map { disclosure(for: $0) } ?? "Subscription details are unavailable."
    }

    static func disclosure(for recurring: RecurringOwnership, now: Date = Date()) -> String {
        if recurring.period == .grace {
            let access = if let date = recurring.gracePeriodExpiration {
                "Premium access continues through \(date.formatted(date: .abbreviated, time: .omitted))."
            } else {
                "Premium access continues during the grace period."
            }
            let renewal = recurring.willAutoRenew == false ? " Auto-renewal is off." : ""
            return "Apple is retrying payment. \(access)\(renewal)"
        }
        let accessEnd = recurring.accessExpiration.flatMap { $0 > now ? $0 : nil }
        if recurring.isInTrial {
            return trialDisclosure(accessEnd: accessEnd, willAutoRenew: recurring.willAutoRenew)
        }
        if recurring.willAutoRenew == true,
           let renewal = recurring.nextRenewalDate, renewal > now
        {
            return "Next renewal date: \(renewal.formatted(date: .abbreviated, time: .omitted))."
        }
        guard let date = accessEnd else {
            guard let willAutoRenew = recurring.willAutoRenew else {
                return "Renewal status and access end date are unavailable."
            }
            return willAutoRenew
                ? "Access end date is unavailable. Auto-renewal is on."
                : "Access end date is unavailable. Auto-renewal is off."
        }
        let dateText = date.formatted(date: .abbreviated, time: .omitted)
        if recurring.willAutoRenew == nil {
            return "Access through \(dateText). Renewal status is unavailable."
        }
        return recurring.willAutoRenew == true
            ? "Access through \(dateText). Auto-renewal is on. The next renewal date is unavailable."
            : "Access expires \(dateText). Auto-renewal is off."
    }

    private static func trialDisclosure(accessEnd: Date?, willAutoRenew: Bool?) -> String {
        let access = accessEnd.map { "Free trial active until \($0.formatted(date: .abbreviated, time: .omitted))." }
            ?? "Free trial is active. Access end date is unavailable."
        let renewal: String = if let willAutoRenew {
            willAutoRenew ? "Renews automatically after the trial." : "Auto-renewal is off."
        } else {
            "Renewal information is unavailable."
        }
        return "\(access) \(renewal)"
    }

    static func separateSubscription(_ recurring: RecurringOwnership) -> String {
        "You also have an active \(recurring.tier.displayName) subscription. \(disclosure(for: recurring))"
    }

    static func lifetimeDisclosure(for entitlement: SubscriptionEntitlementStatus) -> String {
        let purchase = entitlement.lifetimeOwnership.map {
            " Purchased \($0.purchaseDate.formatted(date: .abbreviated, time: .omitted))."
        } ?? ""
        return "You already own Lifetime Access.\(purchase) Your Lifetime purchase has no recurring charge."
    }
}

nonisolated struct OnboardingPurchaseTerms: Equatable {
    enum CustomerContext: Equatable {
        case newEligibleSubscription
        case newIneligibleSubscription
        case newLifetimePurchase
        case ownedSubscription(SubscriptionEntitlementStatus)
        case ownedLifetime(SubscriptionEntitlementStatus)
        case subscriberConsideringSubscription(SubscriptionEntitlementStatus)
        case subscriberConsideringLifetime(SubscriptionEntitlementStatus)

        var isOwnedPlan: Bool {
            switch self {
            case .ownedSubscription, .ownedLifetime: true
            default: false
            }
        }

        var isPlanChange: Bool {
            switch self {
            case .subscriberConsideringSubscription, .subscriberConsideringLifetime: true
            default: false
            }
        }
    }

    let tier: SubscriptionProductTier
    let price: Decimal
    let displayPrice: String
    let dueToday: String?
    let billingPeriod: String?
    let includesTrial: Bool
    let customerContext: CustomerContext

    init(ownedLifetime entitlement: SubscriptionEntitlementStatus) {
        tier = .lifetime
        price = 0
        displayPrice = ""
        dueToday = nil
        billingPeriod = nil
        includesTrial = false
        customerContext = .ownedLifetime(entitlement)
    }

    init?(
        tier: SubscriptionProductTier,
        product: Product,
        isIntroEligible: Bool,
        entitlement: SubscriptionEntitlementStatus = .inactive
    ) {
        guard product.id == tier.productID else { return nil }
        self.tier = tier
        price = product.price
        displayPrice = product.displayPrice

        if tier == .lifetime {
            guard product.type == .nonConsumable else { return nil }
            billingPeriod = nil
            includesTrial = false
        } else {
            guard let subscription = product.subscription,
                  product.type == .autoRenewable,
                  Self.hasExpectedBillingPeriod(subscription.subscriptionPeriod, for: tier),
                  let period = Self.billingPeriod(subscription.subscriptionPeriod)
            else { return nil }
            billingPeriod = period
            if isIntroEligible, !entitlement.isActive, let offer = subscription.introductoryOffer {
                guard offer.paymentMode == .freeTrial, offer.period.unit == .day,
                      offer.period.value == 3, offer.periodCount == 1
                else {
                    // An eligible, unrecognized offer could still be applied by Apple.
                    return nil
                }
                includesTrial = true
            } else {
                includesTrial = false
            }
        }

        customerContext = Self.customerContext(tier: tier, includesTrial: includesTrial, entitlement: entitlement)
        switch customerContext {
        case .newEligibleSubscription:
            dueToday = Decimal.zero.formatted(product.priceFormatStyle)
        case .newIneligibleSubscription, .newLifetimePurchase:
            dueToday = product.displayPrice
        case .ownedSubscription, .ownedLifetime, .subscriberConsideringSubscription, .subscriberConsideringLifetime:
            dueToday = nil
        }
    }

    private static func customerContext(
        tier: SubscriptionProductTier,
        includesTrial: Bool,
        entitlement: SubscriptionEntitlementStatus
    ) -> CustomerContext {
        if entitlement.hasLifetimeAccess {
            return .ownedLifetime(entitlement)
        }
        if entitlement.isActive, entitlement.activeTier == tier {
            return .ownedSubscription(entitlement)
        }
        if entitlement.isSubscriptionActive, tier == .lifetime {
            return .subscriberConsideringLifetime(entitlement)
        }
        if entitlement.isSubscriptionActive {
            return .subscriberConsideringSubscription(entitlement)
        }
        if tier == .lifetime {
            return .newLifetimePurchase
        }
        return includesTrial ? .newEligibleSubscription : .newIneligibleSubscription
    }

    var planName: String {
        switch tier {
        case .annual: "Annual Premium"
        case .monthly: "Monthly Premium"
        case .lifetime: "Lifetime Access"
        }
    }

    var recurringAmount: String? {
        billingPeriod.map { "\(displayPrice) every \($0)" }
    }

    var reviewTitle: String {
        switch customerContext {
        case .ownedSubscription, .ownedLifetime: "Your current plan"
        case .subscriberConsideringSubscription, .subscriberConsideringLifetime: "Review plan change"
        case .newEligibleSubscription, .newIneligibleSubscription, .newLifetimePurchase: "Review payment"
        }
    }

    var finalActionTitle: String {
        switch customerContext {
        case .ownedSubscription: "View plan details"
        case .ownedLifetime: "Done"
        case .subscriberConsideringSubscription: "Continue with Apple"
        case .subscriberConsideringLifetime: "Buy Lifetime Access"
        case .newEligibleSubscription: "Start 3-Day Free Trial"
        case .newIneligibleSubscription: "Subscribe Now"
        case .newLifetimePurchase: "Unlock Lifetime Access"
        }
    }

    var ownershipDisclosure: String? {
        switch customerContext {
        case let .ownedSubscription(entitlement):
            entitlement.recurring.map { SubscriptionBillingPresentation.disclosure(for: $0) }
        case let .ownedLifetime(entitlement):
            SubscriptionBillingPresentation.lifetimeDisclosure(for: entitlement)
        default: nil
        }
    }

    var separateSubscriptionDisclosure: String? {
        guard case let .ownedLifetime(entitlement) = customerContext,
              let recurring = entitlement.recurring
        else { return nil }
        return SubscriptionBillingPresentation.separateSubscription(recurring)
    }

    var planChangeDisclosure: String? {
        switch customerContext {
        case .subscriberConsideringSubscription:
            "Current plan: \(currentPlanName). Selected plan: \(planName) · \(recurringAmount ?? displayPrice). " +
                "Apple confirms applicable billing and timing."
        case .subscriberConsideringLifetime:
            "Lifetime Access is a one-time purchase. Your current subscription may renew independently; " +
                "manage it in Apple ID Settings. Apple confirms billing."
        default: nil
        }
    }

    private var currentPlanName: String {
        let currentTier: SubscriptionProductTier? = switch customerContext {
        case let .subscriberConsideringSubscription(entitlement), let .subscriberConsideringLifetime(entitlement):
            entitlement.activeTier
        default: nil
        }
        return switch currentTier {
        case .annual: "Annual Premium"
        case .monthly: "Monthly Premium"
        case .lifetime: "Lifetime Access"
        case nil: "Active subscription"
        }
    }

    var planDisclosure: String {
        switch customerContext {
        case .ownedSubscription:
            return ownershipDisclosure ?? "You already have this subscription."
        case .ownedLifetime:
            return "You already own Lifetime Access. Lifetime is a one-time purchase."
        case .subscriberConsideringSubscription:
            return "This is an alternative to your current subscription. Apple confirms billing and timing."
        case .subscriberConsideringLifetime:
            return "This one-time purchase does not automatically cancel your current subscription."
        default: break
        }
        guard let billingPeriod else {
            return "One-time non-consumable purchase charged to your Apple ID. No recurring charges or auto-renewal."
        }
        let price = "\(displayPrice)/\(billingPeriod)"
        let billing = includesTrial
            ? "After the 3-day free trial, your Apple ID will be charged \(price)."
            : "Billed at \(price) to your Apple ID."
        return billing + " " + PaywallPresentationHelper.cancellationDisclosure(includesTrial: includesTrial)
    }

    private static func billingPeriod(_ period: Product.SubscriptionPeriod) -> String? {
        let unit: String
        switch period.unit {
        case .day: unit = "day"
        case .week: unit = "week"
        case .month: unit = "month"
        case .year: unit = "year"
        @unknown default: return nil
        }
        return period.value == 1 ? unit : "\(period.value) \(unit)s"
    }

    private static func hasExpectedBillingPeriod(
        _ period: Product.SubscriptionPeriod,
        for tier: SubscriptionProductTier
    ) -> Bool {
        guard period.value == 1 else { return false }
        return switch (tier, period.unit) {
        case (.monthly, .month), (.annual, .year): true
        default: false
        }
    }
}
