import SwiftUI
import UIKit

enum MeProfilePresentationHelper {
    static func greetingText(displayName: String?) -> String {
        let trimmed = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Hi there" : "Hi, \(trimmed)"
    }

    static func formattedDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .omitted)
    }
}

struct MeProfileView: View {
    @Bindable var model: AppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openURL) private var openURL
    @State private var confirmLogOut = false
    @State private var isManageSubscriptionsPresented = false
    @State private var isResolvingManageSubscriptions = false

    var body: some View {
        ZStack {
            HomeBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    planCard
                    menu
                    founderCard
                }
                .padding(AppAccessibility.contentPadding(for: dynamicTypeSize))
                .padding(.bottom, 24)
                .frame(maxWidth: 680, alignment: .leading)
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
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
        HStack(spacing: 14) {
            Circle()
                .fill(HomeScreenPalette.iconBackground)
                .frame(width: 64, height: 64)
                .overlay {
                    Circle()
                        .stroke(HomeScreenPalette.blueBorder, lineWidth: 1.2)
                }
                .overlay {
                    Image(systemName: "moon.stars.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(HomeScreenPalette.iconTint)
                }
                .accessibilityHidden(true)

            Text(MeProfilePresentationHelper.greetingText(displayName: model.profile?.displayName))
                .font(AppFont.latoBold(size: 28, relativeTo: .title))
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.75)

            Spacer(minLength: 8)

            headerBadge
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder
    private var headerBadge: some View {
        let entitlement = model.subscriptionEntitlement
        if entitlement.hasLifetimeAccess {
            badgePill(
                title: "LIFETIME",
                foreground: Color(red: 1.0, green: 0.84, blue: 0.0),
                background: Color(red: 1.0, green: 0.84, blue: 0.0).opacity(0.15),
                border: Color(red: 1.0, green: 0.84, blue: 0.0).opacity(0.75),
                isBold: true,
                identifier: "me.badge.lifetime"
            )
        } else if entitlement.isActive {
            if entitlement.isInTrial {
                badgePill(
                    title: "TRIAL",
                    foreground: HomeScreenPalette.iconTint,
                    background: HomeScreenPalette.iconBackground,
                    border: HomeScreenPalette.iconTint.opacity(0.75),
                    isBold: true,
                    identifier: "me.badge.trial"
                )
            } else {
                badgePill(
                    title: "PREMIUM",
                    foreground: HomeScreenPalette.accent,
                    background: HomeScreenPalette.accent.opacity(0.18),
                    border: HomeScreenPalette.accent.opacity(0.75),
                    isBold: true,
                    identifier: "me.badge.premium"
                )
            }
        } else {
            badgePill(
                title: "FREE",
                foreground: HomeScreenPalette.textSecondary,
                background: HomeScreenPalette.cardSecondary,
                border: HomeScreenPalette.cardBorder,
                isBold: false,
                identifier: "me.badge.free"
            )
        }
    }

    private func badgePill(
        title: String,
        foreground: Color,
        background: Color,
        border: Color,
        isBold: Bool,
        identifier: String
    ) -> some View {
        Text(title)
            .font(AppTypographyRole.label)
            .fontWeight(isBold ? .bold : .semibold)
            .foregroundStyle(foreground)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(background, in: Capsule())
            .overlay {
                Capsule().stroke(border, lineWidth: 1.2)
            }
            .accessibilityIdentifier(identifier)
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
        .background(HomeScreenPalette.card, in: RoundedRectangle(cornerRadius: 24))
        .overlay {
            RoundedRectangle(cornerRadius: 24)
                .stroke(HomeScreenPalette.cardBorder, lineWidth: 1.2)
        }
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
                            .foregroundStyle(HomeScreenPalette.accent)
                        Text("Annual Premium")
                            .font(AppTypographyRole.cardTitle)
                            .foregroundStyle(.white)
                    } else {
                        Image(systemName: "sparkles")
                            .foregroundStyle(HomeScreenPalette.accent)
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
                .foregroundStyle(HomeScreenPalette.textSecondary)
            } else if let expiration = entitlement.expirationDate {
                let dateText = MeProfilePresentationHelper.formattedDate(expiration)
                if entitlement.isInTrial {
                    Text("Free trial active until \(dateText). Renews automatically.")
                        .font(AppTypographyRole.supporting)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                } else if entitlement.isAutoRenewOn {
                    Text("Renews automatically on \(dateText). Cancel anytime.")
                        .font(AppTypographyRole.supporting)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                } else {
                    Text("Access active through \(dateText). Auto-renewal is off.")
                        .font(AppTypographyRole.supporting)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                }
            } else {
                Text("Full access to all soundscapes, custom comfort recordings, and morning check-in history.")
                    .font(AppTypographyRole.supporting)
                    .foregroundStyle(HomeScreenPalette.textSecondary)
            }

            HStack {
                Button("View all plans") {
                    model.presentPaywall(source: "me_profile")
                }
                .font(AppTypographyRole.footnote)
                .foregroundStyle(HomeScreenPalette.accent)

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
                    .foregroundStyle(.white.opacity(0.9))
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
                        .foregroundStyle(HomeScreenPalette.accent)
                    Text("Free Plan")
                        .font(AppTypographyRole.cardTitle)
                        .foregroundStyle(.white)
                }
                Spacer()
                Text("Standard Access")
                    .font(AppTypographyRole.caption)
                    .foregroundStyle(HomeScreenPalette.textSecondary)
            }

            Text(
                "Upgrade to unlock unlimited curated soundscapes, personal comfort voice recordings, " +
                    "and sleep check-in history."
            )
            .font(AppTypographyRole.supporting)
            .foregroundStyle(HomeScreenPalette.textSecondary)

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
                            colors: [HomeScreenPalette.accent, HomeScreenPalette.iconTint],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        in: RoundedRectangle(cornerRadius: 18)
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
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .disabled(model.isRestoring)
            .accessibilityIdentifier("me.restorePurchases")

            if let errorMessage = model.purchaseErrorMessage {
                HStack(spacing: 10) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(HomeScreenPalette.iconTint)
                    Text(errorMessage)
                        .font(AppTypographyRole.caption)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        model.purchaseErrorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(HomeScreenPalette.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss restore message")
                }
                .padding(12)
                .background(HomeScreenPalette.cardSecondary, in: RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(HomeScreenPalette.blueBorder, lineWidth: 1)
                }
            }
        }
    }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("ACCOUNT")
                .font(AppTypographyRole.label)
                .foregroundStyle(HomeScreenPalette.textSecondary.opacity(0.75))
                .padding(.bottom, 10)
            row("person.fill", "Account", accessibilityIdentifier: "me.row.account") { model.open(.account) }
            row("pencil", "Edit Profile") { model.open(.editProfile) }
            row("bell.fill", "Notifications", detail: model.reminderAuthorization == .authorized ? "On" : "Off") {
                model.manageNotifications()
            }
            row("lock.shield.fill", "Privacy & Data", accessibilityIdentifier: "me.row.privacyData") {
                model.open(.dataPrivacy)
            }
            row("questionmark.circle.fill", "Help and Legal", accessibilityIdentifier: "me.row.helpLegal") {
                model.open(.helpLegal)
            }

            Text("PREFERENCES")
                .font(AppTypographyRole.label)
                .foregroundStyle(HomeScreenPalette.textSecondary.opacity(0.75))
                .padding(.top, 24)
                .padding(.bottom, 10)
            row("headphones", "Audio library", isLocked: !model.checkAccess(for: .curatedAudio)) {
                model.open(.curatedAudioLibrary)
            }
            row("mic.fill", "Personal audio", isLocked: !model.checkAccess(for: .personalAudio)) {
                model.open(.audioLibrary)
            }
            row("clock.arrow.circlepath", "Check-in history", isLocked: !model.checkAccess(for: .checkInHistory)) {
                model.open(.checkInHistory)
            }
            row("gearshape.fill", "Default Settings") { model.open(.defaultSettings) }

            logoutRow { confirmLogOut = true }
        }
    }

    private var founderCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(HomeScreenPalette.iconTint)
                    .frame(width: 44, height: 44)
                    .background(HomeScreenPalette.iconBackground, in: RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(HomeScreenPalette.blueBorder, lineWidth: 1)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text(LegalSupport.founderName)
                        .font(AppTypographyRole.cardTitle)
                        .foregroundStyle(.white)
                    Text("Founder")
                        .font(AppTypographyRole.caption)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                }

                Spacer()

                Text("FOUNDER")
                    .font(AppTypographyRole.label)
                    .foregroundStyle(HomeScreenPalette.accent)
            }

            Text(
                "Building this for you, because I've been there too. " +
                    "I would like to hear about your experience and feedback directly."
            )
            .font(AppTypographyRole.supporting)
            .foregroundStyle(HomeScreenPalette.textSecondary)

            Button { openURL(LegalSupport.supportEmailURL) } label: {
                VStack(spacing: 3) {
                    Text("Connect to the founder")
                        .font(AppTypographyRole.control)
                        .foregroundStyle(.white)
                    Text(LegalSupport.supportEmail)
                        .font(AppTypographyRole.caption)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(HomeScreenPalette.iconBackground, in: RoundedRectangle(cornerRadius: 16))
                .overlay {
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(HomeScreenPalette.blueBorder, lineWidth: 1)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Connect to the founder")
        }
        .padding(20)
        .background(HomeScreenPalette.cardSecondary, in: RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .stroke(HomeScreenPalette.cardBorder, lineWidth: 1.2)
        }
    }

    private func logoutRow(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: "rectangle.portrait.and.arrow.right")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color.red.opacity(0.9))
                    .frame(width: 44, height: 44)
                    .background(
                        Color.red.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 12)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.red.opacity(0.35), lineWidth: 1)
                    }
                    .accessibilityHidden(true)
                Text("Log Out")
                    .font(AppFont.inter(size: 18, relativeTo: .body, weight: .medium))
                    .foregroundStyle(Color.red.opacity(0.92))
                Spacer()
            }
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
        .padding(.top, 12)
        .accessibilityIdentifier("me.logOut")
    }

    private func row(
        _ symbolName: String,
        _ title: String,
        detail: String? = nil,
        isLocked: Bool = false,
        accessibilityIdentifier: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            AppHaptics.secondaryCTA(hapticsEnabled: model.settings?.hapticsEnabled != false)
            action()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: symbolName)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(HomeScreenPalette.iconTint)
                    .frame(width: 44, height: 44)
                    .background(
                        HomeScreenPalette.iconBackground,
                        in: RoundedRectangle(cornerRadius: 12)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(HomeScreenPalette.blueBorder, lineWidth: 1)
                    }
                    .accessibilityHidden(true)
                Text(title)
                    .font(AppFont.inter(size: 18, relativeTo: .body, weight: .medium))
                    .foregroundStyle(.white)
                Spacer()
                if isLocked {
                    Label("Premium", systemImage: "lock.fill")
                        .font(AppTypographyRole.caption)
                        .foregroundStyle(HomeScreenPalette.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(HomeScreenPalette.accent.opacity(0.16), in: Capsule())
                        .overlay {
                            Capsule()
                                .stroke(HomeScreenPalette.accent.opacity(0.45), lineWidth: 1)
                        }
                } else if let detail {
                    Text(detail)
                        .font(AppTypographyRole.footnote)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                }
                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(HomeScreenPalette.textSecondary.opacity(0.8))
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
        .modifier(OptionalAccessibilityIdentifierModifier(identifier: accessibilityIdentifier))
    }
}

private struct OptionalAccessibilityIdentifierModifier: ViewModifier {
    let identifier: String?

    func body(content: Content) -> some View {
        if let identifier {
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }
}

private struct CosmicTextFieldModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .foregroundStyle(.white)
            .tint(HomeScreenPalette.accent)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(HomeScreenPalette.cardSecondary, in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(HomeScreenPalette.blueBorder, lineWidth: 1.2)
            }
    }
}

struct EditProfileView: View {
    @Bindable var model: AppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    private var isSaveDisabled: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ZStack {
            HomeBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Edit Profile")
                        .font(AppTypographyRole.hero)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Display name")
                            .font(AppTypographyRole.footnote)
                            .foregroundStyle(HomeScreenPalette.textSecondary)

                        TextField(
                            "",
                            text: $name,
                            prompt: Text("Display name")
                                .foregroundStyle(HomeScreenPalette.textSecondary.opacity(0.6))
                        )
                        .textContentType(.name)
                        .modifier(CosmicTextFieldModifier())
                        .accessibilityIdentifier("profile.displayName")
                    }

                    Button {
                        model.updateDisplayName(name)
                        dismiss()
                    } label: {
                        Text("Save")
                            .font(AppTypographyRole.control)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(
                                LinearGradient(
                                    colors: [HomeScreenPalette.accent, HomeScreenPalette.iconTint],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ),
                                in: RoundedRectangle(cornerRadius: 16)
                            )
                            .opacity(isSaveDisabled ? 0.45 : 1)
                    }
                    .buttonStyle(.plain)
                    .disabled(isSaveDisabled)
                }
                .padding(AppAccessibility.contentPadding(for: dynamicTypeSize))
                .frame(maxWidth: 680, alignment: .leading)
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .onAppear { name = model.profile?.displayName ?? "" }
        .navigationBarBackButtonHidden(false)
    }
}

struct DefaultSupportSettingsView: View {
    @Bindable var model: AppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var sleep: DefaultEpisodeSupport = .quickSleep
    @State private var post: DefaultEpisodeSupport = .calmingAudio
    @State private var partnerName = ""
    @State private var partnerPhoneNumber = ""
    @State private var hapticsEnabled = true

    var body: some View {
        ZStack {
            HomeBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Default settings")
                        .font(AppTypographyRole.sectionTitle)

                    Text("Choose your sleep defaults and the support option you want to record after an episode.")
                        .font(AppTypographyRole.supporting)
                        .foregroundStyle(HomeScreenPalette.textSecondary)

                    Text("Support partner")
                        .font(AppTypographyRole.control)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.top, 10)

                    Text(
                        "Add one phone number to enable an explicit call from the grounding screen. " +
                            "This stays on this device."
                    )
                    .font(AppTypographyRole.supporting)
                    .foregroundStyle(HomeScreenPalette.textSecondary)

                    TextField(
                        "",
                        text: $partnerName,
                        prompt: Text("Name (optional)")
                            .foregroundStyle(HomeScreenPalette.textSecondary.opacity(0.6))
                    )
                    .textContentType(.name)
                    .modifier(CosmicTextFieldModifier())

                    TextField(
                        "",
                        text: $partnerPhoneNumber,
                        prompt: Text("Phone number")
                            .foregroundStyle(HomeScreenPalette.textSecondary.opacity(0.6))
                    )
                    .textContentType(.telephoneNumber)
                    .keyboardType(.phonePad)
                    .modifier(CosmicTextFieldModifier())
                    .accessibilityIdentifier("settings.partnerPhoneNumber")

                    Text("Tactile feedback")
                        .font(AppTypographyRole.control)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.top, 8)

                    Toggle("Haptic feedback", isOn: Binding(
                        get: { hapticsEnabled },
                        set: { newValue in
                            hapticsEnabled = newValue
                            AppHaptics.toggleChanged(isOn: newValue, hapticsEnabled: newValue)
                            model.setHapticsEnabled(newValue)
                        }
                    ))
                    .tint(HomeScreenPalette.accent)
                    .padding(14)
                    .background(HomeScreenPalette.cardSecondary, in: RoundedRectangle(cornerRadius: 16))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(HomeScreenPalette.cardBorder, lineWidth: 1)
                    }
                    .accessibilityIdentifier("settings.hapticsToggle")

                    Text("Sleep Alarm Preference")
                        .font(AppTypographyRole.control)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.top, 8)

                    option(
                        "moon.stars.fill",
                        "Quick Sleep",
                        "Short calming audio designed to help you fall asleep faster.",
                        .quickSleep,
                        $sleep
                    )
                    option(
                        "waveform",
                        "Long Sleep Aid",
                        "Extended overnight support audio for deeper sleep.",
                        .longSleepAid,
                        $sleep
                    )

                    Text("Post - Episode Support")
                        .font(AppTypographyRole.control)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.top, 8)

                    option(
                        "phone.fill",
                        "Call Partner",
                        "Make an explicit call from the grounding screen.",
                        .callPartner,
                        $post
                    )
                    option(
                        "music.note",
                        "Calming Audio",
                        "Play guided calming audio after detection.",
                        .calmingAudio,
                        $post
                    )
                    option(
                        "mic.fill",
                        "Partner Voice",
                        "Play a recorded voice message from your partner.",
                        .partnerVoice,
                        $post
                    )

                    Button {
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
                    } label: {
                        Text("Save Preferences")
                            .font(AppTypographyRole.control)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(
                                LinearGradient(
                                    colors: [HomeScreenPalette.accent, HomeScreenPalette.iconTint],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ),
                                in: RoundedRectangle(cornerRadius: 18)
                            )
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 12)
                }
                .padding(AppAccessibility.contentPadding(for: dynamicTypeSize))
                .padding(.bottom, 24)
                .frame(maxWidth: 680, alignment: .leading)
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .onAppear {
            sleep = model.settings?.defaultSleepSupport ?? .quickSleep
            post = model.settings?.defaultPostEpisodeSupport ?? .calmingAudio
            partnerName = model.partnerContact?.name ?? ""
            partnerPhoneNumber = model.partnerContact?.phoneNumber ?? ""
            hapticsEnabled = model.settings?.hapticsEnabled ?? true
        }
    }

    private func option(
        _ symbolName: String,
        _ title: String,
        _ subtitle: String,
        _ value: DefaultEpisodeSupport,
        _ selection: Binding<DefaultEpisodeSupport>
    ) -> some View {
        let isSelected = selection.wrappedValue == value
        return Button {
            AppHaptics.selectionChanged(hapticsEnabled: model.settings?.hapticsEnabled != false)
            selection.wrappedValue = value
        } label: {
            HStack(spacing: 14) {
                Image(systemName: symbolName)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(HomeScreenPalette.iconTint)
                    .frame(width: 44, height: 44)
                    .background(HomeScreenPalette.iconBackground, in: RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(HomeScreenPalette.blueBorder, lineWidth: 1)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(AppTypographyRole.control)
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(AppTypographyRole.caption)
                        .foregroundStyle(HomeScreenPalette.textSecondary)
                }

                Spacer()

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? HomeScreenPalette.accent : HomeScreenPalette.textSecondary
                        .opacity(0.6))
                    .font(.title3)
            }
            .padding(14)
            .background(
                isSelected ? HomeScreenPalette.card : HomeScreenPalette.cardSecondary,
                in: RoundedRectangle(cornerRadius: 18)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(
                        isSelected ? HomeScreenPalette.accent : HomeScreenPalette.cardBorder,
                        lineWidth: isSelected ? 1.5 : 1
                    )
            }
        }
        .buttonStyle(.plain)
    }
}
