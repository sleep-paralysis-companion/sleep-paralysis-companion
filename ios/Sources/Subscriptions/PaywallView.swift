import StoreKit
import SwiftUI

nonisolated enum PaywallPresentation: Equatable {
    case inApp
    case onboarding
}

/// Shared native checkout used by onboarding and every in-app premium gate.
@MainActor
struct PaywallView: View {
    @Bindable var model: AppModel
    var presentation: PaywallPresentation = .inApp
    var onSkip: () -> Void = {}
    var sessionID: UUID?

    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.openURL) private var openURL

    @State var selectedTier: SubscriptionProductTier
    @State var productsByTier: [SubscriptionProductTier: Product] = [:]
    @State private var introEligibilityByTier: [SubscriptionProductTier: Bool] = [:]
    @State var productLoadState: PaywallProductLoadState = .loading
    @State var onboardingStep = OnboardingPurchaseStep.plan
    @State var isCheckingPurchaseTerms = false
    @State var reviewTermsRevision = 0
    @State var onboardingConfirmation = OnboardingConfirmationRunner<OnboardingPurchaseTerms>()
    @State private var activeLegalURL: IdentifiableLegalURL?
    @State private var isManageSubscriptionsPresented = false
    @State var isResolvingManageSubscriptions = false

    init(
        model: AppModel,
        presentation: PaywallPresentation = .inApp,
        sessionID: UUID? = nil,
        onSkip: @escaping () -> Void = {}
    ) {
        self.model = model
        self.presentation = presentation
        self.sessionID = sessionID
        self.onSkip = onSkip
        let startingTier = presentation == .inApp && model.subscriptionEntitlement.isActive
            ? model.subscriptionEntitlement.activeTier ?? .annual
            : .annual
        _selectedTier = State(initialValue: startingTier)
    }

    var body: some View {
        Group {
            if presentation == .onboarding {
                onboardingPage
            } else {
                inAppPage
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(model.isPurchasing || presentation == .onboarding)
        .sheet(item: $activeLegalURL) { item in
            SafariSheetView(url: item.url).ignoresSafeArea()
        }
        .spcManageSubscriptionsSheet(
            isPresented: $isManageSubscriptionsPresented,
            subscriptionGroupID: model.subscriptionGroupID
        )
        .onChange(of: isManageSubscriptionsPresented) { wasPresented, isPresented in
            if wasPresented, !isPresented {
                Task { await model.refreshSubscriptionStatus() }
            }
        }
        .onChange(of: model.subscriptionEntitlement) { oldEntitlement, newEntitlement in
            if newEntitlement.hasLifetimeAccess, !oldEntitlement.hasLifetimeAccess {
                showLifetimeOwnership()
            } else if oldEntitlement.hasLifetimeAccess, !newEntitlement.hasLifetimeAccess {
                selectedTier = newEntitlement.activeTier ?? .annual
                reviewTermsRevision = 0
                onboardingStep = .plan
            }
        }
        .task { await loadProducts() }
    }

    private var inAppPage: some View {
        onboardingPage
    }

    var closeLabel: String {
        presentation == .onboarding ? "Skip" : "Close"
    }

    var closeIdentifier: String {
        presentation == .onboarding ? "onboardingPlan.skip" : "paywall.dismiss"
    }

    var checkoutCloseIdentifier: String {
        presentation == .onboarding ? "onboarding.checkout.skip" : "paywall.dismiss"
    }

    var planTitleIdentifier: String {
        presentation == .onboarding ? "onboarding.plan.title" : "paywall.plan.title"
    }

    var trialTitleIdentifier: String {
        presentation == .onboarding ? "onboarding.trial.title" : "paywall.trial.title"
    }

    var reviewTitleIdentifier: String {
        presentation == .onboarding ? "onboarding.review.title" : "paywall.review.title"
    }

    var closeAction: () -> Void {
        presentation == .onboarding ? onSkip : {
            guard model.paywallSessionID == sessionID else { return }
            model.dismissPaywall()
        }
    }

    func showLifetimeOwnership() {
        selectedTier = .lifetime
        reviewTermsRevision = 0
        onboardingStep = .plan
    }

    var selectedTerms: OnboardingPurchaseTerms? {
        if model.subscriptionEntitlement.hasLifetimeAccess {
            return OnboardingPurchaseTerms(ownedLifetime: model.subscriptionEntitlement)
        }
        guard productLoadState == .loaded, let product = productsByTier[selectedTier] else { return nil }
        return OnboardingPurchaseTerms(
            tier: selectedTier,
            product: product,
            isIntroEligible: isIntroEligible(for: selectedTier),
            entitlement: model.subscriptionEntitlement
        )
    }

    var checkoutBusy: Bool {
        isCheckingPurchaseTerms || model.isPurchasing || model.isRestoring
    }

    func select(_ tier: SubscriptionProductTier) {
        guard !model.subscriptionEntitlement.hasLifetimeAccess else { return }
        AppHaptics.selectionChanged(hapticsEnabled: model.settings?.hapticsEnabled != false)
        selectedTier = tier
    }

    func manageSubscription() {
        guard !isResolvingManageSubscriptions else { return }
        Task {
            isResolvingManageSubscriptions = true
            defer { isResolvingManageSubscriptions = false }
            if let groupID = await model.resolveSubscriptionGroupID(), !groupID.isEmpty {
                isManageSubscriptionsPresented = true
            } else {
                openURL(LegalSupport.manageSubscriptionsURL)
            }
        }
    }

    var annualSavingsPercentage: Int? {
        guard let annual = productsByTier[.annual], let monthly = productsByTier[.monthly] else { return nil }
        return PaywallPresentationHelper.annualSavingsPercentage(
            annualPrice: annual.price,
            monthlyPrice: monthly.price
        )
    }

    func isIntroEligible(for tier: SubscriptionProductTier) -> Bool {
        guard tier.hasIntroductoryTrial, !model.subscriptionEntitlement.isActive else { return false }
        return introEligibilityByTier[tier] ?? false
    }

    var isPurchaseButtonDisabled: Bool {
        PaywallPresentationHelper.isPurchaseDisabled(
            selectedTier: selectedTier,
            entitlement: model.subscriptionEntitlement,
            loadState: productLoadState,
            hasSelectedProduct: productsByTier[selectedTier] != nil,
            isTransactionInProgress: model.isPurchasing || model.isRestoring
        )
    }

    func loadProducts(showLoading: Bool = true) async {
        if showLoading {
            productLoadState = .loading
        }
        do {
            let products = try await model.subscriptionService.loadProducts()
            var map: [SubscriptionProductTier: Product] = [:]
            for product in products {
                if let tier = SubscriptionProductTier(productID: product.id) {
                    map[tier] = product
                }
            }
            guard !map.isEmpty else {
                productsByTier = [:]
                introEligibilityByTier = [:]
                productLoadState = .failed("Subscription options are currently unavailable. Please try again.")
                return
            }
            let eligibility = await model.subscriptionService.introOfferEligibility()
            productsByTier = map
            introEligibilityByTier = eligibility
            productLoadState = .loaded
        } catch {
            productsByTier = [:]
            introEligibilityByTier = [:]
            productLoadState =
                .failed("We couldn't load subscription options right now. Check your connection and try again.")
        }
    }

    var loadingStateCard: some View {
        VStack(spacing: 12) {
            ProgressView().tint(OnboardingPurchasePalette.green)
            Text("Loading subscription options...")
                .font(AppTypographyRole.footnote)
                .foregroundStyle(HomeScreenPalette.textSecondary)
        }
        .frame(maxWidth: .infinity).padding(24)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
    }

    func loadErrorCard(message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark").font(.title2)
            Text(message).font(AppTypographyRole.footnote).multilineTextAlignment(.center)
            Button("Try Again") { Task { await loadProducts() } }
                .font(AppTypographyRole.control)
                .padding(.horizontal, 20).padding(.vertical, 10)
                .background(.white.opacity(0.12), in: Capsule())
                .accessibilityIdentifier("paywall.retryLoad")
        }
        .frame(maxWidth: .infinity).padding(20)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder var purchaseStatusBanners: some View {
        if let pending = model.purchasePendingMessage {
            PaywallStatusBanner(text: pending, style: .pending) { model.purchasePendingMessage = nil }
        }
        if let error = model.purchaseErrorMessage {
            PaywallStatusBanner(text: error, style: .error) { model.purchaseErrorMessage = nil }
        }
    }

    var restorePurchasesButton: some View {
        Button {
            AppHaptics.secondaryCTA(hapticsEnabled: model.settings?.hapticsEnabled != false)
            Task { await model.restorePurchases() }
        } label: {
            HStack(spacing: 6) {
                if model.isRestoring {
                    ProgressView().tint(.white).scaleEffect(0.8)
                }
                Text("Restore Purchases")
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isPurchasing || model.isRestoring)
        .accessibilityIdentifier("paywall.restore")
    }

    var termsOfUseButton: some View {
        Button { activeLegalURL = IdentifiableLegalURL(url: LegalSupport.termsURL) } label: {
            Text("Terms").frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Terms of Use (EULA)")
        .accessibilityIdentifier("paywall.terms")
    }

    var privacyPolicyButton: some View {
        Button { activeLegalURL = IdentifiableLegalURL(url: LegalSupport.privacyURL) } label: {
            Text("Privacy").frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Privacy Policy")
        .accessibilityIdentifier("paywall.privacy")
    }

    func primaryButton(
        title: String,
        identifier: String,
        isDisabled: Bool,
        showsProgress: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            AppHaptics.primaryCTA(hapticsEnabled: model.settings?.hapticsEnabled != false)
            action()
        } label: {
            HStack(spacing: 8) {
                if showsProgress {
                    ProgressView().tint(.white)
                }
                Text(title)
                    .font(AppFont.interSemiBold(size: 17, relativeTo: .headline))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16).padding(.vertical, 15)
            .frame(maxWidth: .infinity, minHeight: 60)
            .background(
                NightPrimaryAction.gradient,
                in: RoundedRectangle(cornerRadius: NightPrimaryAction.cornerRadius)
            )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.55 : 1)
        .accessibilityIdentifier(identifier)
    }
}
