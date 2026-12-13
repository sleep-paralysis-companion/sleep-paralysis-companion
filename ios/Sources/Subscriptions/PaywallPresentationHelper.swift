import Foundation
import StoreKit

nonisolated enum PaywallProductLoadState: Equatable, Sendable {
    case loading
    case loaded
    case failed(String)
}

nonisolated struct PaywallBadge: Identifiable, Equatable, Sendable {
    enum Style: Equatable, Sendable {
        case trial
        case bestValue
        case oneTime
        case currentPlan
    }

    let title: String
    let style: Style

    var id: String {
        title
    }
}

nonisolated enum PaywallPresentationHelper {
    /// Computes the localized monthly equivalent of an annual price using the product's currency format style.
    static func annualMonthlyEquivalent(
        annualPrice: Decimal,
        formatStyle: Decimal.FormatStyle.Currency
    ) -> String {
        let monthly = annualPrice / Decimal(12)
        return monthly.formatted(formatStyle)
    }

    /// Computes the percentage saved by choosing annual billing over 12 months of monthly billing.
    /// Returns `nil` when inputs are non-positive or annual is not cheaper.
    static func annualSavingsPercentage(
        annualPrice: Decimal,
        monthlyPrice: Decimal
    ) -> Int? {
        let yearlyAtMonthlyRate = monthlyPrice * Decimal(12)
        guard yearlyAtMonthlyRate > 0, annualPrice > 0, annualPrice < yearlyAtMonthlyRate else {
            return nil
        }
        let ratio = NSDecimalNumber(decimal: annualPrice).doubleValue
            / NSDecimalNumber(decimal: yearlyAtMonthlyRate).doubleValue
        let percent = Int((1.0 - ratio) * 100.0 + 0.5)
        return percent > 0 ? percent : nil
    }

    static func priceText(
        for tier: SubscriptionProductTier,
        product: Product?
    ) -> String {
        guard let product else {
            return "—"
        }
        switch tier {
        case .annual:
            let monthlyEq = annualMonthlyEquivalent(
                annualPrice: product.price,
                formatStyle: product.priceFormatStyle
            )
            return "\(product.displayPrice)/year • \(monthlyEq)/mo"
        case .monthly:
            return "\(product.displayPrice)/month"
        case .lifetime:
            return product.displayPrice
        }
    }

    static func badges(
        for tier: SubscriptionProductTier,
        isEligibleForIntroOffer: Bool,
        savingsPercentage: Int?,
        isCurrentPlan: Bool
    ) -> [PaywallBadge] {
        var result: [PaywallBadge] = []
        if isCurrentPlan {
            result.append(PaywallBadge(title: "Current Plan", style: .currentPlan))
        }
        switch tier {
        case .annual:
            if !isCurrentPlan, isEligibleForIntroOffer {
                result.append(PaywallBadge(title: "3-Day Free Trial", style: .trial))
            }
            if let savingsPercentage {
                result.append(PaywallBadge(title: "Save \(savingsPercentage)%", style: .bestValue))
            } else {
                result.append(PaywallBadge(title: "Best Value", style: .bestValue))
            }
        case .monthly:
            if !isCurrentPlan, isEligibleForIntroOffer {
                result.append(PaywallBadge(title: "3-Day Free Trial", style: .trial))
            }
        case .lifetime:
            if !isCurrentPlan {
                result.append(PaywallBadge(title: "One-Time", style: .oneTime))
            }
        }
        return result
    }

    static func subtitle(
        for tier: SubscriptionProductTier,
        displayPrice: String?,
        isEligibleForIntroOffer: Bool,
        isCurrentPlan: Bool
    ) -> String {
        if isCurrentPlan {
            switch tier {
            case .lifetime:
                return "Unlocked forever. All premium features are active."
            case .annual, .monthly:
                return "Your active plan. Manage or change anytime in Apple ID Settings."
            }
        }
        let price = displayPrice ?? tier.referencePriceUSD
        switch tier {
        case .annual:
            if isEligibleForIntroOffer {
                return "3 days free, then \(price)/year. Cancel anytime."
            }
            return "\(price)/year. Cancel anytime."
        case .monthly:
            if isEligibleForIntroOffer {
                return "3 days free, then \(price)/month. Cancel anytime."
            }
            return "\(price)/month. Cancel anytime."
        case .lifetime:
            return "Pay once, keep forever. No recurring renewal."
        }
    }

    static func ctaTitle(
        for tier: SubscriptionProductTier,
        isEligibleForIntroOffer: Bool,
        entitlement: SubscriptionEntitlementStatus
    ) -> String {
        if entitlement.hasLifetimeAccess {
            return "Done"
        }
        if entitlement.isActive, entitlement.activeTier == tier {
            return "View plan details"
        }
        switch tier {
        case .annual, .monthly:
            return isEligibleForIntroOffer ? "Start 3-Day Free Trial" : "Subscribe Now"
        case .lifetime:
            return "Unlock Lifetime Access"
        }
    }

    static func isPurchaseDisabled(
        selectedTier: SubscriptionProductTier,
        entitlement: SubscriptionEntitlementStatus,
        loadState: PaywallProductLoadState,
        hasSelectedProduct: Bool,
        isTransactionInProgress: Bool
    ) -> Bool {
        if isTransactionInProgress {
            return true
        }
        if loadState != .loaded || !hasSelectedProduct {
            return true
        }
        if entitlement.hasLifetimeAccess {
            return true
        }
        if entitlement.isActive, entitlement.activeTier == selectedTier {
            return true
        }
        return false
    }

    static func cancellationDisclosure(includesTrial: Bool) -> String {
        let period = includesTrial ? "the trial or current period" : "the current period"
        return "Subscriptions auto-renew unless canceled in Apple ID Settings at least 24 hours before \(period) ends."
    }

    static func billingDisclosure(
        for tier: SubscriptionProductTier,
        displayPrice: String?,
        isEligibleForIntroOffer: Bool,
        entitlement: SubscriptionEntitlementStatus
    ) -> String {
        if entitlement.hasLifetimeAccess {
            return SubscriptionBillingPresentation.lifetimeDisclosure(for: entitlement)
        }
        if entitlement.isActive, entitlement.activeTier == tier {
            return currentPlanDisclosure(entitlement)
        }
        if entitlement.isSubscriptionActive {
            return alternativePlanDisclosure(for: tier)
        }
        switch tier {
        case .lifetime:
            return "One-time non-consumable purchase charged to your Apple ID. No recurring charges or auto-renewal."
        case .annual, .monthly:
            let period = tier == .annual ? "year" : "month"
            let priceSegment = displayPrice.map { "\($0)/\(period)" } ?? "the selected plan price"
            if isEligibleForIntroOffer, !entitlement.isActive {
                return "After the 3-day free trial, your Apple ID will be charged \(priceSegment). " +
                    cancellationDisclosure(includesTrial: true)
            }
            return "Billed at \(priceSegment) to your Apple ID. " + cancellationDisclosure(includesTrial: false)
        }
    }

    private static func currentPlanDisclosure(_ entitlement: SubscriptionEntitlementStatus) -> String {
        if entitlement.recurring?.period == .grace {
            return SubscriptionBillingPresentation.disclosure(for: entitlement)
        }
        if entitlement.isInTrial, let expirationDate = entitlement.expirationDate, expirationDate > Date() {
            return "Your current trial ends \(expirationDate.formatted(date: .abbreviated, time: .omitted))."
        }
        if !entitlement.isAutoRenewStatusKnown {
            return "Your current plan is active. Renewal details are unavailable."
        }
        if entitlement.isAutoRenewOn, let renewalDate = entitlement.recurring?.nextRenewalDate, renewalDate > Date() {
            return "Your current plan renews on \(renewalDate.formatted(date: .abbreviated, time: .omitted)). " +
                "Renewal amount unavailable."
        }
        if !entitlement.isAutoRenewOn, let expirationDate = entitlement.expirationDate, expirationDate > Date() {
            return "Your current access ends \(expirationDate.formatted(date: .abbreviated, time: .omitted)). " +
                "Auto-renewal is off."
        }
        return "Your current plan is active. Renewal details are unavailable."
    }

    private static func alternativePlanDisclosure(for tier: SubscriptionProductTier) -> String {
        guard tier == .lifetime else {
            return "This is an alternative to your current subscription. Apple confirms applicable billing and timing."
        }
        return "Lifetime Access is a one-time purchase. Your current subscription may renew independently; " +
            "manage it in Apple ID Settings."
    }
}
