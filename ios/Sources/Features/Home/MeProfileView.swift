import SwiftUI
import UIKit

struct MeProfileView: View {
    @Bindable var model: AppModel
    @Environment(\.openURL) private var openURL
    @State private var confirmLogOut = false
    @State private var isManageSubscriptionsPresented = false
    @State private var isResolvingManageSubscriptions = false

    var body: some View {
        NightScreen {
            VStack(alignment: .leading, spacing: 28) {
                header
                planCard
                founderCard
                menu
            }
            .padding(.bottom, 24)
        }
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
        .confirmationDialog("Log Out?", isPresented: $confirmLogOut) {
            Button("Log Out", role: .destructive) {
                model.signOut()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Protected local data remains on this device and requires the same account to reopen.")
        }
    }

    private var header: some View {
        HStack(spacing: 16) {
            ZStack(alignment: .bottomTrailing) {
                Circle().fill(Color.purple.opacity(0.62)).frame(width: 76, height: 76)
                    .overlay { Image(systemName: "moon.fill").font(.system(size: 40)).foregroundStyle(.yellow) }
                Circle().fill(.green).frame(width: 18, height: 18).overlay { Circle().stroke(.black, lineWidth: 3) }
            }
            Text("Hi, \(model.profile?.displayName ?? "")")
                .font(AppFont.latoBold(size: 34, relativeTo: .largeTitle)).lineLimit(1)
            Spacer(minLength: 0)
            headerBadge
        }
    }

    @ViewBuilder
    private var headerBadge: some View {
        let entitlement = model.subscriptionEntitlement
        if entitlement.hasLifetimeAccess {
            Text("LIFETIME")
                .font(AppTypographyRole.label)
                .fontWeight(.bold)
                .foregroundStyle(Color(red: 1.0, green: 0.84, blue: 0.0))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color(red: 1.0, green: 0.84, blue: 0.0).opacity(0.15), in: Capsule())
                .overlay { Capsule().stroke(Color(red: 1.0, green: 0.84, blue: 0.0).opacity(0.8), lineWidth: 1.5) }
                .accessibilityIdentifier("me.badge.lifetime")
        } else if entitlement.isActive {
            if entitlement.isInTrial {
                Text("TRIAL")
                    .font(AppTypographyRole.label)
                    .fontWeight(.bold)
                    .foregroundStyle(Color.cyan)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.cyan.opacity(0.15), in: Capsule())
                    .overlay { Capsule().stroke(Color.cyan.opacity(0.8), lineWidth: 1.5) }
                    .accessibilityIdentifier("me.badge.trial")
            } else {
                Text("PREMIUM")
                    .font(AppTypographyRole.label)
                    .fontWeight(.bold)
                    .foregroundStyle(Color(red: 0.72, green: 0.61, blue: 1.0))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.purple.opacity(0.25), in: Capsule())
                    .overlay { Capsule().stroke(Color.purple.opacity(0.8), lineWidth: 1.5) }
                    .accessibilityIdentifier("me.badge.premium")
            }
        } else {
            Text("FREE")
                .font(AppTypographyRole.label)
                .foregroundStyle(Color(red: 0.72, green: 0.61, blue: 1.0))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .overlay { Capsule().stroke(Color.purple.opacity(0.6), lineWidth: 1) }
                .accessibilityIdentifier("me.badge.free")
        }
    }

    private var planCard: some View {
        let entitlement = model.subscriptionEntitlement
        return VStack(alignment: .leading, spacing: 16) {
            if entitlement.isActive {
                activePlanContent(entitlement: entitlement)
            } else {
                freePlanContent
            }
        }
        .padding(20)
        .background(Color.indigo.opacity(0.24), in: RoundedRectangle(cornerRadius: 28))
        .overlay { RoundedRectangle(cornerRadius: 28).stroke(Color.indigo.opacity(0.65)) }
    }

    private func activePlanContent(entitlement: SubscriptionEntitlementStatus) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 8) {
                    if entitlement.hasLifetimeAccess {
                        Image(systemName: "crown.fill")
                            .foregroundStyle(Color(red: 1.0, green: 0.84, blue: 0.0))
                        Text("Lifetime Access")
                            .font(AppTypographyRole.cardTitle)
                            .foregroundStyle(.white)
                    } else if entitlement.activeTier == .annual {
                        Image(systemName: "sparkles")
                            .foregroundStyle(Color(red: 0.72, green: 0.61, blue: 1.0))
                        Text("Annual Premium")
                            .font(AppTypographyRole.cardTitle)
                            .foregroundStyle(.white)
                    } else {
                        Image(systemName: "sparkles")
                            .foregroundStyle(Color(red: 0.72, green: 0.61, blue: 1.0))
                        Text("Monthly Premium")
                            .font(AppTypographyRole.cardTitle)
                            .foregroundStyle(.white)
                    }
                }
                Spacer()
                Text(entitlement.hasLifetimeAccess ? "One-Time" : (entitlement.isInTrial ? "3-Day Trial" : "Active"))
                    .font(AppTypographyRole.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(Color.green)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.green.opacity(0.15), in: Capsule())
            }

            if entitlement.hasLifetimeAccess {
                Text(
                    "Unlimited lifetime access to all soundscapes, personal comfort voice recordings, " +
                        "and sleep check-ins."
                )
                .font(AppTypographyRole.supporting)
                .foregroundStyle(.white.opacity(0.72))
            } else if let expiration = entitlement.expirationDate {
                if entitlement.isInTrial {
                    Text("Free trial active until \(formattedDate(expiration)). Renews automatically.")
                        .font(AppTypographyRole.supporting)
                        .foregroundStyle(.white.opacity(0.72))
                } else if entitlement.isAutoRenewOn {
                    Text("Renews automatically on \(formattedDate(expiration)). Cancel anytime.")
                        .font(AppTypographyRole.supporting)
                        .foregroundStyle(.white.opacity(0.72))
                } else {
                    Text("Access active through \(formattedDate(expiration)). Auto-renewal is off.")
                        .font(AppTypographyRole.supporting)
                        .foregroundStyle(.white.opacity(0.72))
                }
            } else {
                Text("Full access to all soundscapes, custom comfort recordings, and morning check-in history.")
                    .font(AppTypographyRole.supporting)
                    .foregroundStyle(.white.opacity(0.72))
            }

            HStack {
                Button("View all plans") {
                    model.presentPaywall(source: "me_profile")
                }
                .font(AppTypographyRole.footnote)
                .foregroundStyle(Color(red: 0.72, green: 0.61, blue: 1.0))

                Spacer()

                if !entitlement.hasLifetimeAccess {
                    Button("Manage subscription") {
                        AppHaptics.secondaryCTA(hapticsEnabled: model.settings?.hapticsEnabled != false)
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
                    }
                    .font(AppTypographyRole.control)
                    .foregroundStyle(Color.white.opacity(0.85))
                    .disabled(isResolvingManageSubscriptions)
                    .accessibilityIdentifier("me.manageSubscription")
                }
            }
            .padding(.top, 4)
        }
    }

    private var freePlanContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "moon.stars.fill")
                        .foregroundStyle(Color.purple.opacity(0.9))
                    Text("Free Plan")
                        .font(AppTypographyRole.cardTitle)
                        .foregroundStyle(.white)
                }
                Spacer()
                Text("Standard Access")
                    .font(AppTypographyRole.caption)
                    .foregroundStyle(.white.opacity(0.58))
            }

            Text(
                "Upgrade to unlock unlimited curated soundscapes, personal comfort voice recordings, " +
                    "and sleep check-in history."
            )
            .font(AppTypographyRole.supporting)
            .foregroundStyle(.white.opacity(0.72))

            Button {
                AppHaptics.primaryCTA(hapticsEnabled: model.settings?.hapticsEnabled != false)
                model.presentPaywall(source: "me_profile")
            } label: {
                Text("Upgrade to Premium")
                    .font(AppTypographyRole.control)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(
                        LinearGradient(
                            colors: [Color.purple.opacity(0.85), Color.blue.opacity(0.85)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        in: RoundedRectangle(cornerRadius: 20)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("me.upgrade")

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
                    }
                    Text("Restore Purchases")
                        .font(AppTypographyRole.footnote)
                        .foregroundStyle(.white.opacity(0.7))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .disabled(model.isRestoring)
            .accessibilityIdentifier("me.restorePurchases")
        }
    }

    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    private var founderCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("👩‍💻")
                    .font(.system(size: 42)); VStack(alignment: .leading) {
                        Text(LegalSupport.founderName)
                            .font(AppTypographyRole.sectionTitle)
                        Text("Founder")
                            .foregroundStyle(.white.opacity(0.58))
                    }; Spacer(); Text("FOUNDER").foregroundStyle(Color(
                        red: 0.72,
                        green: 0.61,
                        blue: 1
                    ))
            }
            Text(
                "Building this for you, because I've been there too. " +
                    "I would like to hear about your experience and feedback directly"
            )
            .font(AppFont.inter(size: 20, relativeTo: .title3)).foregroundStyle(.white.opacity(0.68))
            Button { openURL(LegalSupport.supportEmailURL) } label: {
                VStack(spacing: 4) {
                    Text("Connect to the founder").font(AppTypographyRole.cardTitle)
                    Text(LegalSupport.supportEmail).font(AppTypographyRole.footnote)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(
                    LinearGradient(
                        colors: [.purple.opacity(0.65), .blue.opacity(0.65)],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    in: RoundedRectangle(cornerRadius: 26)
                )
            }
            .accessibilityLabel("Connect to the founder")
        }.padding(28).background(Color.indigo.opacity(0.24), in: RoundedRectangle(cornerRadius: 32))
            .overlay { RoundedRectangle(cornerRadius: 32).stroke(.cyan.opacity(0.45)) }
    }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("ACCOUNT").font(AppTypographyRole.label).foregroundStyle(.white.opacity(0.5)).padding(.bottom, 10)
            row("👤", "Account") { model.open(.account) }
            row("📝", "Edit Profile") { model.open(.editProfile) }
            row("🔔", "Notifications", detail: model.reminderAuthorization == .authorized ? "On" : "Off") {
                model.manageNotifications()
            }
            row("🔒", "Privacy & Data") { model.open(.dataPrivacy) }
            row("❔", "Help and Legal") { model.open(.helpLegal) }
            Text("PREFERENCES")
                .font(AppTypographyRole.label)
                .foregroundStyle(.white.opacity(0.5))
                .padding(.top, 26)
                .padding(.bottom, 10)
            row("🎧", "Audio library", isLocked: !model.checkAccess(for: .curatedAudio)) {
                model.open(.curatedAudioLibrary)
            }
            row("🎙️", "Personal audio", isLocked: !model.checkAccess(for: .personalAudio)) {
                model.open(.audioLibrary)
            }
            row("🕒", "Check-in history", isLocked: !model.checkAccess(for: .checkInHistory)) {
                model.open(.checkInHistory)
            }
            row("⚙️", "Default Settings") { model.open(.defaultSettings) }
            logoutRow { confirmLogOut = true }
        }
    }

    private func logoutRow(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: "rectangle.portrait.and.arrow.right")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.red.opacity(0.85))
                    .frame(width: 48, height: 48)
                    .background(
                        Color.red.opacity(0.15),
                        in: RoundedRectangle(cornerRadius: 13)
                    )
                Text("Log Out")
                    .font(AppFont.inter(size: 20, relativeTo: .title3, weight: .medium))
                    .foregroundStyle(Color.red.opacity(0.9))
                Spacer()
            }
            .padding(.vertical, 12)
        }
        .buttonStyle(.plain)
        .padding(.top, 16)
        .accessibilityIdentifier("me.logOut")
    }

    private func row(
        _ icon: String,
        _ title: String,
        detail: String? = nil,
        isLocked: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            AppHaptics.secondaryCTA(hapticsEnabled: model.settings?.hapticsEnabled != false)
            action()
        } label: {
            HStack(spacing: 16) {
                Text(icon)
                    .font(.title2)
                    .frame(width: 48, height: 48)
                    .background(
                        Color.purple.opacity(0.25),
                        in: RoundedRectangle(cornerRadius: 13)
                    )
                Text(title)
                    .font(AppFont.inter(size: 20, relativeTo: .title3, weight: .medium))
                Spacer()
                if isLocked {
                    Label("Premium", systemImage: "lock.fill")
                        .font(AppTypographyRole.caption)
                        .foregroundStyle(Color(red: 0.72, green: 0.61, blue: 1.0))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.purple.opacity(0.2), in: Capsule())
                } else if let detail {
                    Text(detail).foregroundStyle(.white.opacity(0.6))
                }
                Image(systemName: "chevron.right")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.6))
            }
            .padding(.vertical, 12)
        }
        .buttonStyle(.plain)
    }
}

struct EditProfileView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    var body: some View {
        NightScreen {
            VStack(alignment: .leading, spacing: 24) { Text("Edit Profile").font(AppTypographyRole.hero); TextField(
                "Display name",
                text: $name
            ).textFieldStyle(.roundedBorder).textContentType(.name)
                .accessibilityIdentifier("profile.displayName"); Button("Save") {
                    model.updateDisplayName(name); dismiss()
                }
                .buttonStyle(.borderedProminent).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear { name = model.profile?.displayName ?? "" }.navigationBarBackButtonHidden(false)
    }
}

struct DefaultSupportSettingsView: View {
    @Bindable var model: AppModel
    @State private var sleep: DefaultEpisodeSupport = .quickSleep
    @State private var post: DefaultEpisodeSupport = .calmingAudio
    @State private var partnerName = ""
    @State private var partnerPhoneNumber = ""
    @State private var hapticsEnabled = true

    var body: some View {
        NightScreen {
            VStack(alignment: .leading, spacing: 14) {
                Text("Default settings")
                    .font(AppTypographyRole.sectionTitle); Text(
                        "Choose your sleep defaults and the support option you want to record after an episode."
                    )
                    .foregroundStyle(.white.opacity(0.6)); Text("Support partner")
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.top, 12)
                Text(
                    "Add one phone number to enable an explicit call from the grounding screen. " +
                        "This stays on this device."
                )
                .font(AppTypographyRole.supporting)
                .foregroundStyle(.white.opacity(0.6))
                TextField("Name (optional)", text: $partnerName)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.name)
                TextField("Phone number", text: $partnerPhoneNumber)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.telephoneNumber)
                    .keyboardType(.phonePad)
                    .accessibilityIdentifier("settings.partnerPhoneNumber")
                Text("Tactile feedback")
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.top, 8)
                Toggle("Haptic feedback", isOn: Binding(
                    get: { hapticsEnabled },
                    set: { newValue in
                        hapticsEnabled = newValue
                        AppHaptics.toggleChanged(isOn: newValue, hapticsEnabled: newValue)
                        model.setHapticsEnabled(newValue)
                    }
                ))
                .tint(Color(red: 0.50, green: 0.28, blue: 0.94))
                .accessibilityIdentifier("settings.hapticsToggle")
                Text("Sleep Alarm Preference")
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(
                        .top,
                        8
                    ); option(
                        "☾",
                        "Quick Sleep",
                        "Short calming audio designed to help you fall asleep faster.",
                        .quickSleep,
                        $sleep
                    ); option(
                        "≋",
                        "Long Sleep Aid",
                        "Extended overnight support audio for deeper sleep.",
                        .longSleepAid,
                        $sleep
                    ); Text("Post - Episode Support").foregroundStyle(.white.opacity(0.7)).padding(
                        .top,
                        8
                    ); option(
                        "☎",
                        "Call Partner",
                        "Make an explicit call from the grounding screen.",
                        .callPartner,
                        $post
                    ); option(
                        "♫",
                        "Calming Audio",
                        "Play guided calming audio after detection.",
                        .calmingAudio,
                        $post
                    ); option(
                        "♩",
                        "Partner Voice",
                        "Play a recorded voice message from your partner.",
                        .partnerVoice,
                        $post
                    ); Button("Save Preferences") {
                        AppHaptics.primaryCTA(hapticsEnabled: model.settings?.hapticsEnabled != false)
                        let saved = model.savePartnerCallSettings(
                            sleep: sleep,
                            postEpisode: post,
                            partnerName: partnerName,
                            partnerPhoneNumber: partnerPhoneNumber,
                            hapticsEnabled: hapticsEnabled
                        )
                        if saved {
                            AppHaptics.success(hapticsEnabled: model.settings?.hapticsEnabled != false)
                        } else {
                            AppHaptics.warning(hapticsEnabled: model.settings?.hapticsEnabled != false)
                        }
                    }.buttonStyle(.borderedProminent).frame(maxWidth: .infinity).padding(.top, 12)
            }
        }
        .onAppear {
            sleep = model.settings?.defaultSleepSupport ?? .quickSleep
            post = model.settings?.defaultPostEpisodeSupport ?? .calmingAudio
            partnerName = model.partnerContact?.name ?? ""
            partnerPhoneNumber = model.partnerContact?.phoneNumber ?? ""
            hapticsEnabled = model.settings?.hapticsEnabled ?? true
        }
    }

    private func option(
        _ icon: String,
        _ title: String,
        _ subtitle: String,
        _ value: DefaultEpisodeSupport,
        _ selection: Binding<DefaultEpisodeSupport>
    ) -> some View {
        Button {
            AppHaptics.selectionChanged(hapticsEnabled: model.settings?.hapticsEnabled != false)
            selection.wrappedValue = value
        } label: { HStack { Text(icon).font(.title2).frame(
            width: 46,
            height: 46
        )
        .background(.purple, in: RoundedRectangle(cornerRadius: 7))
        VStack(alignment: .leading) {
            Text(title).font(AppTypographyRole.control)
            Text(subtitle)
                .font(AppTypographyRole.caption)
                .foregroundStyle(.white.opacity(0.55))
        }; Spacer(); Image(systemName: selection.wrappedValue == value ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(.blue).font(.title3)
        }.padding(14).background(
            Color.indigo.opacity(0.35),
            in: RoundedRectangle(cornerRadius: 18)
        ).overlay { RoundedRectangle(cornerRadius: 18).stroke(selection.wrappedValue == value ? .indigo : .clear) } }
            .buttonStyle(.plain)
    }
}
