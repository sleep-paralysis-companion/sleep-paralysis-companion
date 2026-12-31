import SwiftUI

struct DataPrivacyView: View {
    @Bindable var model: AppModel
    @State private var confirmLocalDeletion = false

    var body: some View {
        ZStack {
            HomeBackground()

            List {
                Section("Local protection") {
                    Label(
                        "Questionnaire, history, schedule, and clip metadata use protected " +
                            "account-bound local storage.",
                        systemImage: "lock.shield"
                    )
                    .foregroundStyle(.white)
                    Label(
                        "Personal audio bytes remain in protected app-owned storage on this device.",
                        systemImage: "iphone"
                    )
                    .foregroundStyle(.white)
                }
                .listRowBackground(HomeScreenPalette.cardSecondary)

                Section("Structured export") {
                    Text(
                        "The ZIP includes settings, schedule, check-ins, and a redacted persona.json. " +
                            "It never includes personal audio."
                    )
                    .foregroundStyle(HomeScreenPalette.textSecondary)
                    Button("Create structured export", systemImage: "square.and.arrow.up") {
                        model.createStructuredExport()
                    }
                    .foregroundStyle(HomeScreenPalette.iconTint)
                    .disabled(model.isDeletionCleanupRunning || model.hasPendingLocalDeletionCleanup)
                    if model.exportURL != nil {
                        Label("Protected ZIP ready to share", systemImage: "archivebox")
                            .foregroundStyle(HomeScreenPalette.accent)
                    }
                }
                .listRowBackground(HomeScreenPalette.cardSecondary)

                Section {
                    Button("Delete local data for this account", systemImage: "trash", role: .destructive) {
                        confirmLocalDeletion = true
                    }
                } header: {
                    Text("Delete app data")
                } footer: {
                    Text(
                        "This removes only this account’s data and personal audio from this device. " +
                            "It is distinct from deleting the Supabase account. " +
                            HelpLegalCopy.subscriptionOwnershipNotice
                    )
                    .foregroundStyle(HomeScreenPalette.textSecondary)
                }
                .listRowBackground(HomeScreenPalette.cardSecondary)
            }
            .scrollContentBackground(.hidden)
        }
        .foregroundStyle(.white)
        .tint(HomeScreenPalette.accent)
        .preferredColorScheme(.dark)
        .navigationTitle("Data and privacy")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete this account’s local data?", isPresented: $confirmLocalDeletion) {
            Button("Delete local data", role: .destructive) { model.deleteAllLocalData() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "This removes this account’s local records, schedules, reminders, exports, " +
                    "and personal audio from this device."
            )
        }
        .sheet(
            isPresented: Binding(
                get: { model.exportURL != nil },
                set: {
                    if !$0 {
                        model.cleanupStructuredExport()
                    }
                }
            )
        ) {
            if let url = model.exportURL {
                ShareSheet(items: [url], completion: model.cleanupStructuredExport)
            }
        }
    }
}
