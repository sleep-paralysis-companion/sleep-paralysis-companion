import StoreKit
import SwiftUI

/// Apple App Store Guidelines 2.3, 3.1.1, and 3.1.2 compliant paywall presentation.
@MainActor
struct PaywallView: View {
    @Bindable var model: AppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var selectedTier: SubscriptionProductTier = .annual
    @State private var productsByTier: [SubscriptionProductTier: Product] = [:]
    @State private var introEligibilityByTier: [SubscriptionProductTier: Bool] = [:]
    @State private var productLoadState: PaywallProductLoadState = .loading
    @State private var activeLegalURL: IdentifiableLegalURL?

    var body: some View {
        ZStack {
            paywallBackground

            VStack(spacing: 0) {
                topBar

                ScrollView {
                    VStack(spacing: 20) {
                        header
                        featuresList
                        tierSelectionSection
                    }
                    .padding(.horizontal, AppAccessibility.contentPadding(for: dynamicTypeSize))
                    .padding(.top, 4)
                    .padding(.bottom, 20)
                    .frame(maxWidth: 680)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomFooter
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(model.isPurchasing)
        .sheet(item: $activeLegalURL) { item in
            SafariSheetView(url: item.url)
                .ignoresSafeArea()
        }
        .task {
            await loadProducts()
        }
    }

    // MARK: - Background

    private var paywallBackground: some View {
        ZStack {
            LinearGradient(
                colors: [HomeScreenPalette.backgroundTop, HomeScreenPalette.backgroundBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            RadialGradient(
                colors: [HomeScreenPalette.accent.opacity(0.18), .clear],
                center: .top,
                startRadius: 12,
                endRadius: 340
            )
            .ignoresSafeArea()
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack {
            Spacer()
            Button {
                model.dismissPaywall()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(HomeScreenPalette.textSecondary)
                    .frame(width: 32, height: 32)
                    .background(HomeScreenPalette.cardSecondary, in: Circle())
                    .overlay {
                        Circle()
                            .stroke(HomeScreenPalette.cardBorder, lineWidth: 1)
                    }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityLabel("Dismiss")
            .accessibilityIdentifier("paywall.dismiss")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                HomeScreenPalette.accent.opacity(0.35),
                                HomeScreenPalette.iconBackground.opacity(0.25),
                                .clear,
                            ],
                            center: .center,
                            startRadius: 4,
                            endRadius: 40
                        )
                    )
                    .frame(width: 76, height: 76)

                Image(systemName: "moon.stars.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [.white, HomeScreenPalette.iconTint],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            }

            Text("Unlock Sleep Paralysis Companion")
                .font(AppFont.latoBold(size: 24, relativeTo: .title2))
                .multilineTextAlignment(.center)

            Text("Calm soundscapes, personal comfort voice recordings, and morning check-in history.")
                .font(AppTypographyRole.body)
                .foregroundStyle(HomeScreenPalette.textSecondary)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: - Features

    private var featuresList: some View {
        VStack(alignment: .leading, spacing: 14) {
            featureRow(
                symbol: "headphones",
                title: "Curated Audio Library",
                description: "Access guided soundscapes and offline downloads."
            )
            featureRow(
                symbol: "mic.fill",
                title: "Personal Comfort Voice",
                description: "Record and keep loved ones' reassuring grounding clips on your device."
            )
            featureRow(
                symbol: "text.book.closed.fill",
                title: "Morning Check-ins & History",
                description: "Log descriptive morning check-ins and review your private history."
            )
            featureRow(
                symbol: "lock.shield.fill",
                title: "Private & Local-First",
                description: "Personal audio stays on your device; emergency Sleep Session & alarms are always free."
            )
        }
        .padding(16)
        .background(HomeScreenPalette.card, in: RoundedRectangle(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20)
                .stroke(HomeScreenPalette.cardBorder, lineWidth: 1.2)
        }
    }

    private func featureRow(symbol: String, title: String, description: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(HomeScreenPalette.iconTint)
                .frame(width: 34, height: 34)
                .background(HomeScreenPalette.iconBackground, in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(HomeScreenPalette.blueBorder, lineWidth: 1)
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(AppTypographyRole.control)
                    .foregroundStyle(.white)
                Text(description)
                    .font(AppTypographyRole.footnote)
                    .foregroundStyle(HomeScreenPalette.textSecondary)
            }
        }
    }

    // MARK: - Tier Selection

    private var tierSelectionSection: some View {
        VStack(spacing: 12) {
            if model.subscriptionEntitlement.hasLifetimeAccess {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(HomeScreenPalette.accent)
                    Text("You already own Lifetime Access. All premium features are unlocked on your Apple ID.")
                        .font(AppTypographyRole.footnote)
                        .foregroundStyle(.white)
                    Spacer(minLength: 0)
                }
                .padding(14)
                .background(HomeScreenPalette.card, in: RoundedRectangle(cornerRadius: 14))
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(HomeScreenPalette.accent.opacity(0.65), lineWidth: 1.2)
                }
            }

            switch productLoadState {
            case .loading:
                loadingStateCard
            case let .failed(message):
                loadErrorCard(message: message)
            case .loaded:
                tierCard(
                    tier: .annual,
                    title: "Annual Premium",
                    identifier: "paywall.tier.annual"
                )
                tierCard(
                    tier: .monthly,
                    title: "Monthly Premium",
                    identifier: "paywall.tier.monthly"
                )
                tierCard(
                    tier: .lifetime,
                    title: "Lifetime Access",
                    identifier: "paywall.tier.lifetime"
                )
            }
        }
    }

    private var loadingStateCard: some View {
        VStack(spacing: 12) {
            ProgressView()
                .tint(HomeScreenPalette.accent)
            Text("Loading subscription options...")
                .font(AppTypographyRole.footnote)
                .foregroundStyle(HomeScreenPalette.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(HomeScreenPalette.cardSecondary, in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .stroke(HomeScreenPalette.cardBorder, lineWidth: 1)
        }
    }

    private func loadErrorCard(message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.title2)
                .foregroundStyle(HomeScreenPalette.iconTint)

            Text(message)
                .font(AppTypographyRole.footnote)
                .foregroundStyle(HomeScreenPalette.textSecondary)
                .multilineTextAlignment(.center)

            Button {
                Task {
                    await loadProducts()
                }
            } label: {
                Text("Try Again")
                    .font(AppTypographyRole.control)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(HomeScreenPalette.iconBackground, in: Capsule())
                    .overlay {
                        Capsule()
                            .stroke(HomeScreenPalette.blueBorder, lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("paywall.retryLoad")
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .background(HomeScreenPalette.cardSecondary, in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .stroke(HomeScreenPalette.cardBorder, lineWidth: 1)
        }
    }

    private func tierCard(
        tier: SubscriptionProductTier,
        title: String,
        identifier: String
    ) -> some View {
        let isSelected = selectedTier == tier
        let isCurrentPlan = model.subscriptionEntitlement.isActive
            && model.subscriptionEntitlement.activeTier == tier
        let isDimmed = model.subscriptionEntitlement.hasLifetimeAccess && !isCurrentPlan
        let product = productsByTier[tier]
        let isEligible = isIntroEligible(for: tier)
        let badges = PaywallPresentationHelper.badges(
            for: tier,
            isEligibleForIntroOffer: isEligible,
            savingsPercentage: tier == .annual ? annualSavingsPercentage : nil,
            isCurrentPlan: isCurrentPlan
        )
        let priceText = PaywallPresentationHelper.priceText(for: tier, product: product)
        let subtitle = PaywallPresentationHelper.subtitle(
            for: tier,
            displayPrice: product?.displayPrice,
            isEligibleForIntroOffer: isEligible,
            isCurrentPlan: isCurrentPlan
        )

        return Button {
            AppHaptics.selectionChanged(hapticsEnabled: model.settings?.hapticsEnabled != false)
            selectedTier = tier
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 8) {
                        Text(title)
                            .font(AppTypographyRole.cardTitle)
                            .foregroundStyle(.white)
                            .fixedSize(horizontal: true, vertical: false)

                        badgeRow(badges)

                        Spacer(minLength: 8)

                        selectionIndicator(isSelected: isSelected)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .center, spacing: 8) {
                            Text(title)
                                .font(AppTypographyRole.cardTitle)
                                .foregroundStyle(.white)
                            Spacer(minLength: 8)
                            selectionIndicator(isSelected: isSelected)
                        }
                        if !badges.isEmpty {
                            badgeRow(badges)
                        }
                    }
                }

                Text(priceText)
                    .font(AppFont.interSemiBold(size: 17, relativeTo: .body))
                    .foregroundStyle(.white)

                Text(subtitle)
                    .font(AppTypographyRole.caption)
                    .foregroundStyle(HomeScreenPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? HomeScreenPalette.card : HomeScreenPalette.cardSecondary,
                in: RoundedRectangle(cornerRadius: 18)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(
                        isSelected ? HomeScreenPalette.accent : HomeScreenPalette.cardBorder,
                        lineWidth: isSelected ? 2 : 1
                    )
            }
            .opacity(isDimmed ? 0.6 : 1.0)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    private func badgeRow(_ badges: [PaywallBadge]) -> some View {
        HStack(spacing: 6) {
            ForEach(badges) { badge in
                Text(badge.title)
                    .font(AppTypographyRole.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(badgeForeground(for: badge.style))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(badgeBackground(for: badge.style), in: Capsule())
                    .overlay {
                        Capsule()
                            .stroke(badgeBorder(for: badge.style), lineWidth: 0.8)
                    }
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private func selectionIndicator(isSelected: Bool) -> some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(
                isSelected ? HomeScreenPalette.accent : HomeScreenPalette.textSecondary.opacity(0.6)
            )
    }

    private func badgeForeground(for style: PaywallBadge.Style) -> Color {
        switch style {
        case .bestValue, .currentPlan:
            HomeScreenPalette.accent
        case .trial, .oneTime:
            HomeScreenPalette.iconTint
        }
    }

    private func badgeBackground(for style: PaywallBadge.Style) -> Color {
        switch style {
        case .bestValue, .currentPlan:
            HomeScreenPalette.accent.opacity(0.18)
        case .trial, .oneTime:
            HomeScreenPalette.iconBackground
        }
    }

    private func badgeBorder(for style: PaywallBadge.Style) -> Color {
        switch style {
        case .bestValue, .currentPlan:
            HomeScreenPalette.accent.opacity(0.45)
        case .trial, .oneTime:
            HomeScreenPalette.blueBorder
        }
    }

    // MARK: - Bottom Docked Footer

    private var bottomFooter: some View {
        VStack(spacing: 10) {
            if let pendingMessage = model.purchasePendingMessage {
                statusBanner(
                    text: pendingMessage,
                    style: .pending
                ) {
                    model.purchasePendingMessage = nil
                }
            }

            if let errorMessage = model.purchaseErrorMessage {
                statusBanner(
                    text: errorMessage,
                    style: .error
                ) {
                    model.purchaseErrorMessage = nil
                }
            }

            purchaseButton

            Text(billingDisclosureText)
                .font(AppTypographyRole.caption)
                .foregroundStyle(HomeScreenPalette.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                Button {
                    AppHaptics.secondaryCTA(hapticsEnabled: model.settings?.hapticsEnabled != false)
                    Task {
                        await model.restorePurchases()
                    }
                } label: {
                    HStack(spacing: 6) {
                        if model.isRestoring {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(0.8)
                        }
                        Text("Restore Purchases")
                    }
                }
                .buttonStyle(.plain)
                .disabled(model.isPurchasing || model.isRestoring)
                .accessibilityIdentifier("paywall.restore")

                Text("•")
                    .foregroundStyle(HomeScreenPalette.cardBorder)

                Button("Terms of Use (EULA)") {
                    activeLegalURL = IdentifiableLegalURL(url: LegalSupport.termsURL)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("paywall.terms")

                Text("•")
                    .foregroundStyle(HomeScreenPalette.cardBorder)

                Button("Privacy Policy") {
                    activeLegalURL = IdentifiableLegalURL(url: LegalSupport.privacyURL)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("paywall.privacy")
            }
            .font(AppTypographyRole.caption)
            .foregroundStyle(HomeScreenPalette.iconTint)
        }
        .padding(.horizontal, AppAccessibility.contentPadding(for: dynamicTypeSize))
        .padding(.top, 12)
        .padding(.bottom, 10)
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
        .background(HomeScreenPalette.backgroundBottom.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(HomeScreenPalette.cardBorder.opacity(0.7))
                .frame(height: 1)
        }
    }

    private var purchaseButton: some View {
        let isDisabled = isPurchaseButtonDisabled
        return Button {
            AppHaptics.primaryCTA(hapticsEnabled: model.settings?.hapticsEnabled != false)
            Task {
                await model.purchase(tier: selectedTier)
            }
        } label: {
            HStack(spacing: 8) {
                if model.isPurchasing {
                    ProgressView()
                        .tint(.white)
                }
                Text(ctaButtonTitle)
                    .font(AppFont.interSemiBold(size: 17, relativeTo: .headline))
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .background(
                LinearGradient(
                    colors: [
                        HomeScreenPalette.accent,
                        Color(red: 0.42, green: 0.24, blue: 0.86),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                in: RoundedRectangle(cornerRadius: 22)
            )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.55 : 1.0)
        .accessibilityIdentifier("paywall.purchase")
    }

    private struct StatusBannerStyle {
        let symbol: String
        let symbolColor: Color
        let background: Color
        let border: Color
        let dismissLabel: String
        let identifier: String

        static let pending = Self(
            symbol: "clock.badge.checkmark",
            symbolColor: HomeScreenPalette.iconTint,
            background: HomeScreenPalette.iconBackground,
            border: HomeScreenPalette.blueBorder,
            dismissLabel: "Dismiss pending status",
            identifier: "paywall.pendingMessage"
        )

        static let error = Self(
            symbol: "exclamationmark.triangle.fill",
            symbolColor: .red,
            background: Color.red.opacity(0.18),
            border: Color.red.opacity(0.45),
            dismissLabel: "Dismiss error",
            identifier: "paywall.errorMessage"
        )
    }

    private func statusBanner(
        text: String,
        style: StatusBannerStyle,
        onDismiss: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: style.symbol)
                .foregroundStyle(style.symbolColor)
            Text(text)
                .font(AppTypographyRole.footnote)
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(HomeScreenPalette.textSecondary)
            }
            .frame(minWidth: 32, minHeight: 32)
            .accessibilityLabel(style.dismissLabel)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(style.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(style.border, lineWidth: 1)
        }
        .accessibilityIdentifier(style.identifier)
    }

    // MARK: - Computed Helpers

    private var annualSavingsPercentage: Int? {
        guard let annual = productsByTier[.annual],
              let monthly = productsByTier[.monthly]
        else {
            return nil
        }
        return PaywallPresentationHelper.annualSavingsPercentage(
            annualPrice: annual.price,
            monthlyPrice: monthly.price
        )
    }

    private func isIntroEligible(for tier: SubscriptionProductTier) -> Bool {
        guard tier.hasIntroductoryTrial, !model.subscriptionEntitlement.isActive else {
            return false
        }
        return introEligibilityByTier[tier] ?? false
    }

    private var ctaButtonTitle: String {
        PaywallPresentationHelper.ctaTitle(
            for: selectedTier,
            isEligibleForIntroOffer: isIntroEligible(for: selectedTier),
            entitlement: model.subscriptionEntitlement
        )
    }

    private var isPurchaseButtonDisabled: Bool {
        PaywallPresentationHelper.isPurchaseDisabled(
            selectedTier: selectedTier,
            entitlement: model.subscriptionEntitlement,
            loadState: productLoadState,
            hasSelectedProduct: productsByTier[selectedTier] != nil,
            isTransactionInProgress: model.isPurchasing || model.isRestoring
        )
    }

    private var billingDisclosureText: String {
        PaywallPresentationHelper.billingDisclosure(
            for: selectedTier,
            displayPrice: productsByTier[selectedTier]?.displayPrice,
            isEligibleForIntroOffer: isIntroEligible(for: selectedTier),
            entitlement: model.subscriptionEntitlement
        )
    }

    // MARK: - Product Loading

    private func loadProducts() async {
        productLoadState = .loading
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
                productLoadState = .failed(
                    "Subscription options are currently unavailable. Please try again."
                )
                return
            }
            productsByTier = map
            introEligibilityByTier = await model.subscriptionService.introOfferEligibility()
            if let activeTier = model.subscriptionEntitlement.activeTier {
                selectedTier = activeTier
            }
            productLoadState = .loaded
        } catch {
            productsByTier = [:]
            introEligibilityByTier = [:]
            productLoadState = .failed(
                "We couldn't load subscription options right now. Check your connection and try again."
            )
        }
    }
}
