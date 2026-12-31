import SwiftUI

struct AccountView: View {
    @Bindable var model: AppModel
    @Environment(\.openURL) private var openURL
    @State private var confirmSignOut = false
    @State private var confirmAccountDeletion = false
    @State private var isManageSubscriptionsPresented = false
    @State private var isResolvingManageSubscriptions = false

    private var isRetryingAccountDeletion: Bool {
        if case .failedRecoverable = model.accountDeletionState {
            return true
        }
        return false
    }

    var body: some View {
        ZStack {
            HomeBackground()

            List {
                Section("Signed-in account") {
                    Label("Authenticated with Apple or Google", systemImage: "person.crop.circle.badge.checkmark")
                        .foregroundStyle(.white)
                    Text("Session tokens are stored in Keychain. Sensitive local records remain account-bound.")
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                }
                .listRowBackground(HomeScreenPalette.cardSecondary)

                Section {
                    Button("Sign out", systemImage: "rectangle.portrait.and.arrow.right") {
                        confirmSignOut = true
                    }
                    .foregroundStyle(.white)

                    Button(
                        isRetryingAccountDeletion ? "Retry account deletion" : "Delete Supabase account",
                        systemImage: "person.crop.circle.badge.minus",
                        role: .destructive
                    ) {
                        confirmAccountDeletion = true
                    }
                } footer: {
                    Text(
                        "Deleting the Supabase account is distinct from deleting local app data. " +
                            HelpLegalCopy.subscriptionOwnershipNotice
                    )
                    .foregroundStyle(HomeScreenPalette.textSecondary)
                }
                .listRowBackground(HomeScreenPalette.cardSecondary)

                Section {
                    Button {
                        if let groupID = model.subscriptionGroupID, !groupID.isEmpty {
                            isManageSubscriptionsPresented = true
                        } else {
                            Task {
                                isResolvingManageSubscriptions = true
                                defer { isResolvingManageSubscriptions = false }
                                if let groupID = await model.resolveSubscriptionGroupID(), !groupID.isEmpty {
                                    await Task.yield()
                                    isManageSubscriptionsPresented = true
                                } else {
                                    openURL(LegalSupport.manageSubscriptionsURL)
                                }
                            }
                        }
                    } label: {
                        Label("Manage subscriptions", systemImage: "creditcard")
                            .foregroundStyle(HomeScreenPalette.iconTint)
                    }
                    .disabled(isResolvingManageSubscriptions)
                    .accessibilityIdentifier("account.manageSubscriptions")
                } header: {
                    Text("Apple ID Subscription")
                } footer: {
                    Text(HelpLegalCopy.subscriptionOwnershipNotice)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                }
                .listRowBackground(HomeScreenPalette.cardSecondary)
            }
            .scrollContentBackground(.hidden)
        }
        .foregroundStyle(.white)
        .tint(HomeScreenPalette.accent)
        .preferredColorScheme(.dark)
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .spcManageSubscriptionsSheet(
            isPresented: $isManageSubscriptionsPresented,
            subscriptionGroupID: model.subscriptionGroupID
        )
        .onChange(of: isManageSubscriptionsPresented) { wasPresented, isPresented in
            if wasPresented, !isPresented {
                Task {
                    await model.refreshSubscriptionStatus()
                }
            }
        }
        .confirmationDialog("Sign out?", isPresented: $confirmSignOut) {
            Button("Sign out", role: .destructive) { model.signOut() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Protected local data remains on this device and requires the same account to reopen.")
        }
        .confirmationDialog(
            isRetryingAccountDeletion ? "Retry account deletion?" : "Delete the Supabase account?",
            isPresented: $confirmAccountDeletion
        ) {
            Button("Reauthenticate and continue", role: .destructive) {
                model.deleteRemoteAccount()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(isRetryingAccountDeletion
                ? "The same signed deletion request will be retried. Local data is removed only " +
                "after the server confirms completion."
                : "A fresh provider sign-in is required. Local data is removed only after the " +
                "server confirms account deletion.")
        }
    }
}
