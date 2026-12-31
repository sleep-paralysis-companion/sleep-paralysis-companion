import SwiftUI

enum OnboardingPurchaseStep: Hashable {
    case plan
    case trial
    case review(fromTrial: Bool)
}

struct OnboardingCheckoutPage<Content: View, Footer: View>: View {
    let isTrial: Bool
    let reviewTitle: String
    let onBack: () -> Void
    let closeLabel: String
    let closeIdentifier: String
    let reviewTitleIdentifier: String
    let onSkip: () -> Void
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    navigation
                    if !isTrial {
                        title
                            .padding(.top, 18)
                    }
                    content
                        .padding(.top, isTrial ? 14 : 28)
                    Spacer(minLength: 32)
                    footer
                }
                .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 18 : 25)
                .padding(.top, 4)
                .padding(.bottom, 8)
                .frame(maxWidth: 540)
                .frame(minHeight: geometry.size.height)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
        }
        .background { OnboardingPurchaseBackground() }
    }

    private var navigation: some View {
        HStack {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .background(.white.opacity(0.08), in: Circle())
            }
            .accessibilityLabel("Back")
            .accessibilityIdentifier("onboarding.checkout.back")

            Spacer()

            Button(action: onSkip) {
                Text(closeLabel)
                    .font(AppFont.interSemiBold(size: 15, relativeTo: .body))
                    .foregroundStyle(HomeScreenPalette.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(closeLabel == "Skip" ? "Skip purchase setup" : "Close subscription checkout")
            .accessibilityIdentifier(closeIdentifier)
        }
        .buttonStyle(.plain)
    }

    private var title: some View {
        Text(reviewTitle)
            .font(AppFont.latoBold(size: 28, relativeTo: .largeTitle))
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier(reviewTitleIdentifier)
    }
}

struct OnboardingTrialDetails: View {
    let terms: OnboardingPurchaseTerms
    let titleIdentifier: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 22) {
            ring
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("3 days free")

            Text("How your trial works")
                .font(AppFont.latoBold(size: 28, relativeTo: .largeTitle))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(titleIdentifier)

            VStack(alignment: .leading, spacing: 0) {
                event(
                    symbol: "checkmark",
                    title: "Today",
                    detail: "\(terms.planName) unlocks after you confirm in the App Store.",
                    connectsToNextEvent: true
                )
                if let amount = terms.recurringAmount {
                    event(
                        symbol: "calendar",
                        title: "After three days",
                        detail: "Your subscription begins at \(amount) unless canceled."
                    )
                }
            }

            Text(PaywallPresentationHelper.cancellationDisclosure(includesTrial: true))
                .font(AppTypographyRole.footnote)
                .foregroundStyle(HomeScreenPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var ring: some View {
        VStack(spacing: 1) {
            Text("3")
                .font(AppFont.latoBold(size: 52, relativeTo: .largeTitle))
            Text("days free")
                .font(AppFont.interSemiBold(size: 16, relativeTo: .body))
                .foregroundStyle(HomeScreenPalette.textSecondary)
        }
        .multilineTextAlignment(.center)
        .padding(26)
        .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : 142)
        .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 0 : 142)
        .background(.white.opacity(0.045), in: Circle())
        .overlay {
            Circle()
                .strokeBorder(NightPrimaryAction.gradient, lineWidth: 5)
        }
        .shadow(color: .indigo.opacity(0.55), radius: 20)
    }

    private func event(
        symbol: String,
        title: String,
        detail: String,
        connectsToNextEvent: Bool = false
    ) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(OnboardingPurchasePalette.green)
                .frame(width: 35, height: 35)
                .background(HomeScreenPalette.card, in: Circle())
                .overlay {
                    Circle().strokeBorder(OnboardingPurchasePalette.green.opacity(0.55), lineWidth: 1)
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(AppTypographyRole.cardTitle)
                    .foregroundStyle(OnboardingPurchasePalette.green)
                Text(detail)
                    .font(AppTypographyRole.body)
                    .foregroundStyle(HomeScreenPalette.textSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, connectsToNextEvent ? 24 : 0)
        .background(alignment: .topLeading) {
            if connectsToNextEvent {
                Rectangle()
                    .fill(OnboardingPurchasePalette.green.opacity(0.4))
                    .frame(width: 1)
                    .padding(.top, 17)
                    .padding(.leading, 17)
                    .accessibilityHidden(true)
            }
        }
    }
}

struct OnboardingPaymentSummary: View {
    let terms: OnboardingPurchaseTerms
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 7) {
                Text(terms.planName)
                    .font(AppTypographyRole.cardTitle)
                    .foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("onboarding.review.plan")

                if let amount = terms.recurringAmount {
                    if terms.includesTrial {
                        Text("3-day free trial")
                            .foregroundStyle(OnboardingPurchasePalette.green)
                    }
                    Text(recurringDisclosure(amount: amount))
                        .accessibilityIdentifier("onboarding.review.recurring")
                } else {
                    Text("One-time purchase.")
                }
                if case .subscriberConsideringLifetime = terms.customerContext {
                    Text("Lifetime price: \(terms.displayPrice)")
                        .accessibilityIdentifier("onboarding.review.oneTimePrice")
                }
            }
            .font(AppTypographyRole.body)
            .foregroundStyle(HomeScreenPalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HomeScreenPalette.card, in: RoundedRectangle(cornerRadius: 22))
            .overlay {
                RoundedRectangle(cornerRadius: 22)
                    .strokeBorder(HomeScreenPalette.cardBorder, lineWidth: 1)
            }

            if let dueToday = terms.dueToday {
                Divider().overlay(HomeScreenPalette.cardBorder)
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                    : AnyLayout(HStackLayout(spacing: 10))
                layout {
                    Text("Due today")
                        .font(AppTypographyRole.control)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(dueToday)
                        .font(AppFont.interSemiBold(size: 22, relativeTo: .title2))
                        .foregroundStyle(OnboardingPurchasePalette.green)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Due today, \(dueToday)")
                .accessibilityIdentifier("onboarding.review.due")
            }

            Divider().overlay(HomeScreenPalette.cardBorder)

            VStack(alignment: .leading, spacing: 9) {
                if let disclosure = terms.ownershipDisclosure {
                    Text(disclosure)
                        .accessibilityIdentifier("onboarding.review.ownership")
                } else if let disclosure = terms.planChangeDisclosure {
                    Text(disclosure)
                        .accessibilityIdentifier("onboarding.review.planChange")
                } else {
                    Text("Apple confirms your purchase and bills your Apple ID.")
                }
                if let disclosure = terms.separateSubscriptionDisclosure {
                    Text(disclosure)
                        .accessibilityIdentifier("onboarding.review.separateSubscription")
                }
                if terms.billingPeriod != nil, !terms.customerContext.isOwnedPlan {
                    Text(PaywallPresentationHelper.cancellationDisclosure(includesTrial: terms.includesTrial))
                }
            }
            .font(AppTypographyRole.footnote)
            .foregroundStyle(HomeScreenPalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func recurringDisclosure(amount: String) -> String {
        switch terms.customerContext {
        case .newEligibleSubscription: "After the trial: \(amount)"
        case .newIneligibleSubscription: "Renews at \(amount)"
        case .subscriberConsideringSubscription: "Selected plan: \(amount)"
        case let .ownedSubscription(entitlement):
            if entitlement.recurring?.period == .grace {
                "Billing grace period"
            } else if entitlement.isInTrial {
                "Introductory trial active"
            } else if !entitlement.isAutoRenewStatusKnown {
                "Current subscription · renewal status unavailable"
            } else if entitlement.isAutoRenewOn {
                "Current subscription · auto-renewal on"
            } else {
                "Current subscription · auto-renewal off"
            }
        case .newLifetimePurchase, .ownedLifetime, .subscriberConsideringLifetime: ""
        }
    }
}
