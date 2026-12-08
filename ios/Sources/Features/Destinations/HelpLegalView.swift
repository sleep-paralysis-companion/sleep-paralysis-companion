import SwiftUI

struct HelpLegalView: View {
    var body: some View {
        ZStack {
            HomeBackground()

            List {
                Section("Product boundary") {
                    Text(HelpLegalCopy.productBoundary)
                        .foregroundStyle(.white)
                    Text(HelpLegalCopy.manualEpisodeBoundary)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                }
                .listRowBackground(HomeScreenPalette.cardSecondary)

                Section("Using Sleep Paralysis Companion") {
                    Label(
                        "Choose “I just had an episode” for manual visual grounding.",
                        systemImage: "moon.stars"
                    )
                    .foregroundStyle(.white)
                    Label(HelpLegalCopy.personalAudioBoundary, systemImage: "waveform")
                        .foregroundStyle(.white)
                    Label(HelpLegalCopy.notificationBoundary, systemImage: "bell")
                        .foregroundStyle(.white)
                }
                .listRowBackground(HomeScreenPalette.cardSecondary)

                Section("Subscriptions and billing") {
                    Text(HelpLegalCopy.billingAndRefundSummary)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                    Link(destination: LegalSupport.manageSubscriptionsURL) {
                        Label("Manage Subscriptions", systemImage: "creditcard")
                    }
                    .foregroundStyle(HomeScreenPalette.iconTint)
                    .accessibilityIdentifier("helpLegal.manageSubscriptions")
                    Link(destination: LegalSupport.refundHelpURL) {
                        Label("Request a Refund", systemImage: "arrow.uturn.backward.circle")
                    }
                    .foregroundStyle(HomeScreenPalette.iconTint)
                    .accessibilityIdentifier("helpLegal.refundHelp")
                }
                .listRowBackground(HomeScreenPalette.cardSecondary)

                Section("Legal and support") {
                    Link(destination: LegalSupport.privacyURL) {
                        Label("Privacy", systemImage: "hand.raised")
                    }
                    .foregroundStyle(HomeScreenPalette.iconTint)
                    .accessibilityIdentifier("helpLegal.privacy")
                    Link(destination: LegalSupport.termsURL) {
                        Label("Terms", systemImage: "doc.text")
                    }
                    .foregroundStyle(HomeScreenPalette.iconTint)
                    .accessibilityIdentifier("helpLegal.terms")
                    Link(destination: LegalSupport.supportURL) {
                        Label("Support", systemImage: "questionmark.circle")
                    }
                    .foregroundStyle(HomeScreenPalette.iconTint)
                    .accessibilityIdentifier("helpLegal.support")
                    Link(destination: LegalSupport.accountDeletionURL) {
                        Label("Delete Account", systemImage: "person.crop.circle.badge.minus")
                    }
                    .foregroundStyle(HomeScreenPalette.iconTint)
                    .accessibilityIdentifier("helpLegal.deleteAccount")
                }
                .listRowBackground(HomeScreenPalette.cardSecondary)

                Section("If you need urgent help") {
                    Text(HelpLegalCopy.emergencyBoundary)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                }
                .listRowBackground(HomeScreenPalette.cardSecondary)
            }
            .scrollContentBackground(.hidden)
        }
        .foregroundStyle(.white)
        .tint(HomeScreenPalette.accent)
        .preferredColorScheme(.dark)
        .navigationTitle("Help and legal")
        .navigationBarTitleDisplayMode(.inline)
    }
}
