import Foundation
import StoreKit

/// Strongly typed representation of the subscription products supported by
/// Sleep Paralysis Companion.
///
/// Products:
/// - Monthly auto-renewable subscription with 3-day free trial ($8.99 USD)
/// - Annual auto-renewable subscription with 3-day free trial ($59.99 USD)
/// - Lifelong non-consumable access ($149.99 USD)
nonisolated enum SubscriptionProductTier: String, CaseIterable, Identifiable, Sendable, Hashable, Codable {
    case monthly = "app.sleepcompanion.spc.premium.monthly"
    case annual = "app.sleepcompanion.spc.premium.annual"
    case lifetime = "app.sleepcompanion.spc.premium.lifetime"

    var id: String {
        rawValue
    }

    var productID: String {
        rawValue
    }

    var displayName: String {
        switch self {
        case .monthly:
            "Monthly"
        case .annual:
            "Annual"
        case .lifetime:
            "Lifetime Access"
        }
    }

    var referencePriceUSD: String {
        switch self {
        case .monthly:
            "$8.99"
        case .annual:
            "$59.99"
        case .lifetime:
            "$149.99"
        }
    }

    var isSubscription: Bool {
        self == .monthly || self == .annual
    }

    var isLifetime: Bool {
        self == .lifetime
    }

    var hasIntroductoryTrial: Bool {
        self == .monthly || self == .annual
    }

    var sortOrder: Int {
        switch self {
        case .monthly:
            1
        case .annual:
            2
        case .lifetime:
            3
        }
    }

    static let allProductIDs: Set<String> = Set(allCases.map(\.rawValue))

    init?(productID: String) {
        self.init(rawValue: productID)
    }
}

nonisolated struct ReviewedSubscriptionProduct: Sendable {
    let tier: SubscriptionProductTier
    let product: Product

    var productID: String {
        product.id
    }

    init?(tier: SubscriptionProductTier, product: Product) {
        guard product.id == tier.productID else { return nil }
        self.tier = tier
        self.product = product
    }
}

/// Strongly typed errors for subscription and in-app purchase operations.
///
/// User-facing messages are kept clear and calm, avoiding technical jargon
/// while maintaining precise error categorization for debugging and telemetry.
nonisolated enum SubscriptionError: Error, Equatable, Sendable, LocalizedError {
    case productNotFound(String)
    case unverifiedTransaction(String)
    case accountOwnershipConflict
    case unlinkedPurchase
    case signInRequired
    case purchaseFailed(String)
    case restoreFailed(String)
    case networkError(String)
    case userCancelled
    case unknown(String)

    var errorDescription: String? {
        switch self {
        case .productNotFound:
            "The selected subscription option is currently unavailable. Please try again later."
        case .accountOwnershipConflict:
            "This App Store purchase is linked to another Sleep Paralysis Companion account. " +
                "Sign in to the account you used to purchase it."
        case .unlinkedPurchase:
            "This App Store purchase has no linked app account. Please contact support before buying again."
        case .signInRequired:
            "Sign in to your Sleep Paralysis Companion account to buy or restore a plan."
        case .unverifiedTransaction:
            "We could not verify this transaction with the App Store. Please try again."
        case let .purchaseFailed(message):
            message.isEmpty
                ? "The purchase could not be completed. Please try again."
                : message
        case let .restoreFailed(message):
            message.isEmpty
                ? "We were unable to restore your purchases. Please try again later."
                : message
        case .networkError:
            "A connection error occurred. Please check your internet connection and try again."
        case .userCancelled:
            "The purchase was cancelled."
        case let .unknown(message):
            message.isEmpty
                ? "An unexpected error occurred. Please try again."
                : message
        }
    }
}

/// Result of an in-app purchase attempt through StoreKit 2.
nonisolated enum PurchaseOutcome: Sendable {
    case success(Transaction)
    case mockSuccess(SubscriptionProductTier)
    case pending
    case userCancelled
    case failed(SubscriptionError)

    var isSuccess: Bool {
        switch self {
        case .success, .mockSuccess:
            true
        default:
            false
        }
    }

    var transaction: Transaction? {
        if case let .success(transaction) = self {
            return transaction
        }
        return nil
    }

    var error: SubscriptionError? {
        if case let .failed(error) = self {
            return error
        }
        return nil
    }
}

typealias Product = StoreKit.Product

nonisolated struct LifetimeOwnership: Equatable, Sendable {
    let purchaseDate: Date
    let transactionID: UInt64?
}

nonisolated struct RecurringOwnership: Equatable, Sendable {
    enum Period: Equatable, Sendable {
        case subscribed
        case grace
        case unknown
    }

    let tier: SubscriptionProductTier
    let period: Period
    let paidPeriodExpiration: Date?
    let gracePeriodExpiration: Date?
    let nextRenewalDate: Date?
    /// A nil value means Apple renewal information is unavailable.
    let willAutoRenew: Bool?
    let isInTrial: Bool
    let originalPurchaseDate: Date?
    let transactionID: UInt64?

    var accessExpiration: Date? {
        switch period {
        case .subscribed: paidPeriodExpiration
        case .grace: gracePeriodExpiration
        case .unknown: nil
        }
    }
}

/// Lifetime is the primary access source when both purchases are present.
nonisolated struct SubscriptionEntitlementStatus: Equatable, Sendable {
    let lifetimeOwnership: LifetimeOwnership?
    let recurring: RecurringOwnership?
    private let observedRevocation: Bool

    init(lifetime: LifetimeOwnership? = nil, recurring: RecurringOwnership? = nil, revoked: Bool = false) {
        lifetimeOwnership = lifetime
        self.recurring = recurring
        observedRevocation = revoked
    }

    static let inactive = SubscriptionEntitlementStatus()

    static let active = SubscriptionEntitlementStatus.active(
        tier: .annual,
        expirationDate: Date().addingTimeInterval(86400 * 365),
        isInTrial: false,
        isAutoRenewOn: true
    )

    static let revoked = SubscriptionEntitlementStatus(revoked: true)

    static func active(
        tier: SubscriptionProductTier,
        expirationDate: Date?,
        isInTrial: Bool,
        isAutoRenewOn: Bool,
        isAutoRenewStatusKnown: Bool = true,
        originalPurchaseDate: Date? = nil,
        latestTransactionID: UInt64? = nil
    ) -> SubscriptionEntitlementStatus {
        if tier == .lifetime {
            return .lifetime(purchaseDate: originalPurchaseDate ?? Date(), transactionID: latestTransactionID)
        }
        return SubscriptionEntitlementStatus(recurring: RecurringOwnership(
            tier: tier,
            period: .subscribed,
            paidPeriodExpiration: expirationDate,
            gracePeriodExpiration: nil,
            nextRenewalDate: isAutoRenewStatusKnown && isAutoRenewOn ? expirationDate : nil,
            willAutoRenew: isAutoRenewStatusKnown ? isAutoRenewOn : nil,
            isInTrial: isInTrial,
            originalPurchaseDate: originalPurchaseDate,
            transactionID: latestTransactionID
        ))
    }

    static func lifetime(
        purchaseDate: Date = Date(),
        transactionID: UInt64? = nil,
        recurring: RecurringOwnership? = nil
    ) -> SubscriptionEntitlementStatus {
        SubscriptionEntitlementStatus(
            lifetime: LifetimeOwnership(purchaseDate: purchaseDate, transactionID: transactionID),
            recurring: recurring
        )
    }

    var hasLifetimeAccess: Bool {
        lifetimeOwnership != nil
    }

    var isSubscriptionActive: Bool {
        recurring != nil
    }

    var isActive: Bool {
        hasLifetimeAccess || isSubscriptionActive
    }

    var activeTier: SubscriptionProductTier? {
        hasLifetimeAccess ? .lifetime : recurring?.tier
    }

    var isRevoked: Bool {
        !isActive && observedRevocation
    }

    var expirationDate: Date? {
        hasLifetimeAccess ? nil : recurring?.accessExpiration
    }

    var isInTrial: Bool {
        recurring?.isInTrial == true
    }

    var isAutoRenewOn: Bool {
        recurring?.willAutoRenew == true
    }

    var isAutoRenewStatusKnown: Bool {
        recurring?.willAutoRenew != nil
    }

    var originalPurchaseDate: Date? {
        lifetimeOwnership?.purchaseDate ?? recurring?.originalPurchaseDate
    }

    var latestTransactionID: UInt64? {
        hasLifetimeAccess ? lifetimeOwnership?.transactionID : recurring?.transactionID
    }

    var premiumAccess: PremiumAccess {
        isActive ? .active : .unavailable
    }
}
