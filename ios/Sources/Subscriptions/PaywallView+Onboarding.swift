import SwiftUI

extension PaywallView {
    @ViewBuilder
    var onboardingPage: some View {
        switch onboardingStep {
        case .plan:
            OnboardingPlanView(
                closeLabel: closeLabel,
                closeIdentifier: closeIdentifier,
                titleIdentifier: planTitleIdentifier,
                onSkip: closeAction
            ) {
                onboardingTierSelection
            } footer: {
                planFooter
            }
            .disabled(model.isRestoring)
        case .trial:
            checkoutPage(isTrial: true, backTo: .plan)
        case let .review(fromTrial):
            checkoutPage(isTrial: false, backTo: fromTrial ? .trial : .plan)
        }
    }

    private func checkoutPage(isTrial: Bool, backTo: OnboardingPurchaseStep) -> some View {
        OnboardingCheckoutPage(
            isTrial: isTrial,
            reviewTitle: isTrial ? "How your trial works" : (selectedTerms?.reviewTitle ?? "Review payment"),
            onBack: { goBack(to: backTo) },
            closeLabel: closeLabel,
            closeIdentifier: checkoutCloseIdentifier,
            reviewTitleIdentifier: reviewTitleIdentifier,
            onSkip: closeAction,
            content: { checkoutContent(isTrial: isTrial) },
            footer: { checkoutFooter(isTrial: isTrial) }
        )
        .disabled(isCheckingPurchaseTerms || model.isPurchasing)
        .id(onboardingStep)
        .id(reviewTermsRevision)
    }

    private func checkoutFooter(isTrial: Bool) -> some View {
        VStack(spacing: 10) {
            purchaseStatusBanners
            if let terms = selectedTerms {
                if isTrial {
                    primaryButton(
                        title: "Continue to payment",
                        identifier: "onboarding.trial.continue",
                        isDisabled: checkoutBusy
                    ) {
                        guard !model.subscriptionEntitlement.hasLifetimeAccess else {
                            showLifetimeOwnership()
                            return
                        }
                        onboardingStep = .review(fromTrial: true)
                    }
                } else {
                    if terms.customerContext.isOwnedPlan {
                        primaryButton(
                            title: terms.finalActionTitle == "View plan details" ? "Done" : terms.finalActionTitle,
                            identifier: "onboarding.review.confirm",
                            isDisabled: checkoutBusy
                        ) { closeAction() }
                    } else {
                        primaryButton(
                            title: terms.finalActionTitle,
                            identifier: "onboarding.review.confirm",
                            isDisabled: checkoutBusy || isPurchaseButtonDisabled,
                            showsProgress: isCheckingPurchaseTerms || model.isPurchasing
                        ) { confirmPurchase(terms) }
                    }
                    if model.subscriptionEntitlement.isSubscriptionActive {
                        Button("Manage subscription") { manageSubscription() }
                            .font(AppTypographyRole.caption)
                            .foregroundStyle(HomeScreenPalette.textSecondary)
                            .frame(minHeight: 44)
                            .disabled(isResolvingManageSubscriptions)
                            .accessibilityIdentifier("onboarding.manageSubscription")
                    }
                }
            }
            legalActions
        }
    }

    private func goBack(to step: OnboardingPurchaseStep) {
        reviewTermsRevision = 0
        onboardingStep = step
    }

    @ViewBuilder
    private func checkoutContent(isTrial: Bool) -> some View {
        if let terms = selectedTerms {
            if isTrial {
                if terms.includesTrial {
                    OnboardingTrialDetails(terms: terms, titleIdentifier: trialTitleIdentifier)
                } else {
                    checkoutNotice("The free trial is no longer available. Review the current price before continuing.")
                }
            } else {
                VStack(spacing: 18) {
                    if reviewTermsRevision > 0 {
                        checkoutNotice(
                            "Your billing context changed. Review the updated plan details before continuing."
                        )
                    }
                    OnboardingPaymentSummary(terms: terms)
                }
            }
        } else if productLoadState == .loading {
            loadingStateCard
        } else {
            loadErrorCard(message: "This plan is currently unavailable. Try again or go back to choose another plan.")
        }
    }

    private func checkoutNotice(_ message: String) -> some View {
        Text(message)
            .font(AppTypographyRole.body)
            .foregroundStyle(OnboardingPurchasePalette.green)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func confirmPurchase(_ displayedTerms: OnboardingPurchaseTerms) {
        guard !checkoutBusy, !onboardingConfirmation.isRunning,
              isValidConfirmation(for: displayedTerms) else { return }
        isCheckingPurchaseTerms = true
        Task {
            defer { isCheckingPurchaseTerms = false }
            _ = await onboardingConfirmation.confirm(
                displayedTerms: displayedTerms,
                canSubmit: { isValidConfirmation(for: displayedTerms) },
                refresh: {
                    await model.refreshSubscriptionStatus()
                    if model.subscriptionEntitlement.hasLifetimeAccess {
                        showLifetimeOwnership()
                        return nil
                    }
                    await loadProducts(showLoading: false)
                    return selectedTerms
                },
                termsChanged: {
                    reviewTermsRevision += 1
                },
                submit: {
                    guard let product = productsByTier[displayedTerms.tier],
                          let reviewedProduct = ReviewedSubscriptionProduct(tier: displayedTerms.tier, product: product)
                    else { return }
                    if presentation == .onboarding {
                        await model.purchaseOnboarding(tier: displayedTerms.tier, reviewedProduct: reviewedProduct)
                    } else if let sessionID {
                        await model.purchaseCheckout(
                            tier: displayedTerms.tier,
                            reviewedProduct: reviewedProduct,
                            sessionID: sessionID
                        )
                    }
                }
            )
        }
    }

    private func isValidConfirmation(for terms: OnboardingPurchaseTerms) -> Bool {
        let isReviewStep = if case .review = onboardingStep {
            true
        } else {
            false
        }
        let contextIsActive = presentation == .onboarding
            ? model.launchDestination == .chooseYourPlan
            : (model.isPaywallPresented && model.paywallSessionID == sessionID)
        return contextIsActive
            && isReviewStep
            && selectedTier == terms.tier
            && !model.isPurchasing
            && !model.isRestoring
            && !terms.customerContext.isOwnedPlan
            && !model.subscriptionEntitlement.hasLifetimeAccess
            && !(model.subscriptionEntitlement.isActive && model.subscriptionEntitlement.activeTier == terms.tier)
            && (presentation == .inApp || !model.subscriptionEntitlement.isActive)
            && !isPurchaseButtonDisabled
    }

    private var onboardingTierSelection: some View {
        VStack(spacing: 10) {
            switch productLoadState {
            case .loading:
                loadingStateCard
            case let .failed(message):
                loadErrorCard(message: message)
            case .loaded:
                ForEach([SubscriptionProductTier.annual, .monthly, .lifetime]) { tier in
                    onboardingCard(for: tier)
                }
                if selectedTerms == nil {
                    loadErrorCard(message: "This plan is currently unavailable. Choose another plan or try again.")
                }
            }
        }
    }

    private func onboardingCard(for tier: SubscriptionProductTier) -> some View {
        let product = productsByTier[tier]
        let monthlyEquivalent = tier == .annual ? product.map {
            PaywallPresentationHelper.annualMonthlyEquivalent(annualPrice: $0.price, formatStyle: $0.priceFormatStyle)
        } : nil
        return OnboardingPlanCard(
            tier: tier,
            price: product?.displayPrice,
            monthlyEquivalent: monthlyEquivalent,
            savingsPercentage: tier == .annual ? annualSavingsPercentage : nil,
            isCurrentPlan: model.subscriptionEntitlement.isActive && model.subscriptionEntitlement.activeTier == tier,
            isSelected: selectedTier == tier,
            isUnavailable: model.subscriptionEntitlement.hasLifetimeAccess && tier != .lifetime
        ) { select(tier) }
            .opacity(model.subscriptionEntitlement.hasLifetimeAccess && tier != .lifetime ? 0.6 : 1)
    }

    private var planFooter: some View {
        VStack(spacing: 10) {
            purchaseStatusBanners
            if let terms = selectedTerms {
                if terms.customerContext == .ownedLifetime(model.subscriptionEntitlement) {
                    Text("Lifetime Access Active")
                        .font(AppTypographyRole.control)
                        .foregroundStyle(OnboardingPurchasePalette.green)
                        .accessibilityIdentifier("paywall.lifetime.active")
                    primaryButton(
                        title: "View access details",
                        identifier: "onboarding.plan.continue",
                        isDisabled: checkoutBusy
                    ) {
                        onboardingStep = .review(fromTrial: false)
                    }
                    Text(terms.planDisclosure)
                        .font(AppTypographyRole.caption)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if let disclosure = terms.separateSubscriptionDisclosure {
                        Text(disclosure)
                            .font(AppTypographyRole.caption)
                            .foregroundStyle(HomeScreenPalette.textSecondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    primaryButton(
                        title: terms.customerContext
                            .isOwnedPlan ? "View plan details" :
                            (terms.includesTrial ? "See trial details" : "Review payment"),
                        identifier: "onboarding.plan.continue",
                        isDisabled: checkoutBusy || productLoadState != .loaded
                    ) {
                        guard !checkoutBusy else { return }
                        onboardingStep = terms.customerContext.isOwnedPlan
                            ? .review(fromTrial: false)
                            : (terms.includesTrial ? .trial : .review(fromTrial: false))
                    }
                    .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 0 : 14)
                    Text(terms.planDisclosure)
                        .font(AppTypographyRole.caption)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            legalActions
        }
    }

    private var legalActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                restorePurchasesButton
                legalSeparator
                termsOfUseButton
                legalSeparator
                privacyPolicyButton
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(spacing: 2) {
                restorePurchasesButton
                termsOfUseButton
                privacyPolicyButton
            }
        }
        .font(AppTypographyRole.footnote)
        .foregroundStyle(HomeScreenPalette.iconTint)
    }

    private var legalSeparator: some View {
        Text("•").foregroundStyle(HomeScreenPalette.cardBorder).accessibilityHidden(true)
    }
}
