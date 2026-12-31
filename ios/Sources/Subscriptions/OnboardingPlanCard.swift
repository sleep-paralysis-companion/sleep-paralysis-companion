import SwiftUI

struct OnboardingPlanCard: View {
    let tier: SubscriptionProductTier
    let price: String?
    let monthlyEquivalent: String?
    let savingsPercentage: Int?
    let isCurrentPlan: Bool
    let isSelected: Bool
    var isUnavailable = false
    let select: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let secondary = Color(red: 0.70, green: 0.66, blue: 0.81)
    private let green = OnboardingPurchasePalette.green

    var body: some View {
        Button(action: select) {
            HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 13) {
                radio
                VStack(alignment: .leading, spacing: 6) {
                    if let savings {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                priceLine.fixedSize(horizontal: true, vertical: false)
                                savingsLine(savings).fixedSize(horizontal: true, vertical: false)
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                priceLine
                                savingsLine(savings)
                            }
                        }
                    } else {
                        priceLine
                    }

                    Text(detail)
                        .font(AppFont.inter(size: 14, relativeTo: .subheadline, weight: .medium))
                        .foregroundStyle(secondary)

                    if isCurrentPlan {
                        Text("Current Plan")
                            .font(AppTypographyRole.footnote)
                            .foregroundStyle(selectionTint)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 15)
            .frame(minHeight: 78)
            .multilineTextAlignment(.leading)
            .background(fill, in: RoundedRectangle(cornerRadius: 22))
            .overlay {
                RoundedRectangle(cornerRadius: 22)
                    .strokeBorder(border, lineWidth: isSelected ? 1.5 : 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 22))
        }
        .buttonStyle(.plain)
        .disabled(isUnavailable)
        .opacity(isUnavailable ? 0.48 : 1)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(isUnavailable ? "Unavailable while Lifetime Access is active" :
            (isSelected ? "Selected" : "Not selected"))
        .accessibilityIdentifier(identifier)
    }

    private var radio: some View {
        ZStack {
            Circle()
                .strokeBorder(isSelected ? selectionTint : secondary.opacity(0.42), lineWidth: 2)
                .frame(width: 26, height: 26)
            if isSelected {
                Circle()
                    .fill(selectionTint)
                    .frame(width: 14, height: 14)
            }
        }
        .accessibilityHidden(true)
    }

    private var priceLine: Text {
        if isCurrentPlan {
            let title = switch tier {
            case .annual: "Annual Premium"
            case .monthly: "Monthly Premium"
            case .lifetime: "Lifetime Access Active"
            }
            return Text(title)
                .font(AppFont.interSemiBold(size: 17, relativeTo: .body))
                .foregroundStyle(.white)
        }
        let amount = Text(price ?? "—")
            .font(AppFont.interSemiBold(size: 17, relativeTo: .body))
            .foregroundStyle(.white)
        guard price != nil else { return amount }

        let periodLabel = Text(period)
            .font(AppFont.interSemiBold(size: 15, relativeTo: .subheadline))
            .foregroundStyle(tier == .lifetime ? green : Color(red: 0.75, green: 0.70, blue: 0.98))
        return Text("\(amount) \(periodLabel)")
    }

    private var period: String {
        switch tier {
        case .annual: "/ year"
        case .monthly: "/ month"
        case .lifetime: "· One-time"
        }
    }

    private var detail: String {
        if isCurrentPlan {
            return tier == .lifetime ? "Already owned · One-time purchase" : "Current subscription"
        }
        guard price != nil else { return "Price unavailable" }
        switch tier {
        case .annual:
            if let monthlyEquivalent {
                return "Billed annually · \(monthlyEquivalent) / month"
            }
            return "Billed annually"
        case .monthly:
            return "Billed monthly · Cancel anytime"
        case .lifetime:
            return "Lifetime Access"
        }
    }

    private var savings: String? {
        savingsPercentage.map { "Save \($0.formatted(.percent.scale(1)))" }
    }

    private func savingsLine(_ savings: String) -> some View {
        Text(savings)
            .font(AppFont.interSemiBold(size: 15, relativeTo: .subheadline))
            .foregroundStyle(green)
    }

    private var selectionTint: Color {
        tier == .lifetime ? green : Color(red: 0.72, green: 0.59, blue: 1)
    }

    private var fill: Color {
        if tier == .lifetime {
            return isSelected
                ? Color(red: 0.063, green: 0.19, blue: 0.13)
                : Color(red: 0.037, green: 0.11, blue: 0.084)
        }
        return isSelected
            ? Color(red: 0.16, green: 0.13, blue: 0.34)
            : Color(red: 0.078, green: 0.059, blue: 0.19)
    }

    private var border: Color {
        if isSelected {
            return selectionTint.opacity(0.82)
        }
        return tier == .lifetime
            ? Color(red: 0.20, green: 0.43, blue: 0.28)
            : Color(red: 0.29, green: 0.25, blue: 0.49)
    }

    private var accessibilityTitle: String {
        var phrases = [tier.displayName]
        if isCurrentPlan {
            phrases.append(tier == .lifetime ? "Already owned. One-time purchase" : "Current plan")
        } else if let price {
            switch tier {
            case .annual: phrases.append("\(price) per year")
            case .monthly: phrases.append("\(price) per month")
            case .lifetime: phrases.append("\(price), one-time purchase")
            }
            if let monthlyEquivalent {
                phrases.append("Equivalent to \(monthlyEquivalent) per month")
            }
        } else {
            phrases.append("Price unavailable")
        }
        if let savings {
            phrases.append(savings)
        }
        if isCurrentPlan {
            phrases.append("Current Plan")
        }
        return phrases.joined(separator: ", ")
    }

    private var identifier: String {
        switch tier {
        case .annual: "paywall.tier.annual"
        case .monthly: "paywall.tier.monthly"
        case .lifetime: "paywall.tier.lifetime"
        }
    }
}
