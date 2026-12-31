import SwiftUI

enum OnboardingPurchasePalette {
    static let green = Color(red: 0.52, green: 0.83, blue: 0.46)
}

struct OnboardingPlanView<Plans: View, Footer: View>: View {
    let closeLabel: String
    let closeIdentifier: String
    let titleIdentifier: String
    let onSkip: () -> Void
    @ViewBuilder let plans: Plans
    @ViewBuilder let footer: Footer

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    header
                    plans
                        .padding(.top, dynamicTypeSize.isAccessibilitySize ? 30 : 42)
                    Spacer(minLength: 28)
                    footer
                }
                .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 18 : 25)
                .padding(.top, 4)
                .padding(.bottom, 4)
                .frame(maxWidth: 540)
                .frame(minHeight: geometry.size.height)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
        }
        .background {
            OnboardingPurchaseBackground()
        }
    }

    private var header: some View {
        VStack(spacing: 0) {
            if dynamicTypeSize.isAccessibilitySize {
                skipButton
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }

            MoonMark(size: 108)
                .offset(x: -3)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .topTrailing) {
                    if !dynamicTypeSize.isAccessibilitySize {
                        skipButton
                    }
                }

            Text("Sleep Paralysis Companion")
                .font(AppFont.inter(size: 16, relativeTo: .subheadline, weight: .medium))
                .foregroundStyle(Color(red: 0.68, green: 0.62, blue: 0.87))
                .padding(.top, -10)

            Text("Choose your plan")
                .font(AppFont.latoBold(size: 28, relativeTo: .largeTitle))
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(titleIdentifier)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var skipButton: some View {
        Button(action: onSkip) {
            Text(closeLabel)
                .font(AppFont.interSemiBold(size: 15, relativeTo: .body))
                .foregroundStyle(HomeScreenPalette.textSecondary)
                .padding(.horizontal, 8)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(closeLabel == "Skip" ? "Skip plan selection" : "Close subscription plans")
        .accessibilityIdentifier(closeIdentifier)
    }
}

struct OnboardingPurchaseBackground: View {
    var body: some View {
        ZStack {
            NightBackground()
            LinearGradient(
                colors: [
                    Color(red: 0.017, green: 0.011, blue: 0.07).opacity(0.64),
                    Color(red: 0.026, green: 0.013, blue: 0.13).opacity(0.42),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            OnboardingPlanConstellations()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct OnboardingPlanConstellations: View {
    private let points: [CGPoint] = [
        CGPoint(x: 0.09, y: 0.20),
        CGPoint(x: 0.15, y: 0.24),
        CGPoint(x: 0.21, y: 0.17),
        CGPoint(x: 0.79, y: 0.29),
        CGPoint(x: 0.86, y: 0.34),
        CGPoint(x: 0.92, y: 0.25),
        CGPoint(x: 0.12, y: 0.66),
        CGPoint(x: 0.18, y: 0.70),
        CGPoint(x: 0.24, y: 0.64),
        CGPoint(x: 0.77, y: 0.77),
        CGPoint(x: 0.84, y: 0.73),
        CGPoint(x: 0.91, y: 0.79),
    ]

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Path { path in
                    path.move(to: point(at: 0, in: proxy.size))
                    path.addLine(to: point(at: 1, in: proxy.size))
                    path.addLine(to: point(at: 2, in: proxy.size))
                    path.move(to: point(at: 3, in: proxy.size))
                    path.addLine(to: point(at: 4, in: proxy.size))
                    path.addLine(to: point(at: 5, in: proxy.size))
                    path.move(to: point(at: 6, in: proxy.size))
                    path.addLine(to: point(at: 7, in: proxy.size))
                    path.addLine(to: point(at: 8, in: proxy.size))
                    path.move(to: point(at: 9, in: proxy.size))
                    path.addLine(to: point(at: 10, in: proxy.size))
                    path.addLine(to: point(at: 11, in: proxy.size))
                }
                .stroke(
                    HomeScreenPalette.iconTint.opacity(0.25),
                    style: StrokeStyle(lineWidth: 0.8, lineCap: .round, dash: [2, 5])
                )

                ForEach(points.indices, id: \.self) { index in
                    Circle()
                        .fill(
                            index.isMultiple(of: 3)
                                ? Color.white.opacity(0.45)
                                : HomeScreenPalette.iconTint.opacity(0.40)
                        )
                        .frame(width: index.isMultiple(of: 3) ? 2.8 : 1.8)
                        .position(point(at: index, in: proxy.size))
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func point(at index: Int, in size: CGSize) -> CGPoint {
        CGPoint(x: points[index].x * size.width, y: points[index].y * size.height)
    }
}
