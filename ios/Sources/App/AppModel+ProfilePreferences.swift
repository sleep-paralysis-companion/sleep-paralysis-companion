import UIKit

@MainActor
extension AppModel {
    var restorationValue: String {
        guard let profileID, launchDestination == .home else { return "" }
        return restorationCodec.encode(
            RouteRestorationEnvelope(
                profileID: profileID,
                selectedTab: selectedTab,
                path: path,
                sheet: usesInstallation ? nil : presentedSheet,
                generation: installationGeneration
            )
        ) ?? ""
    }

    var selectedCheckIn: SubmittedCheckIn? {
        checkIns.first { $0.id == selectedCheckInID }
    }

    var isAuthenticationConfigured: Bool {
        usesInstallation ? installation?.current === self : authentication.isConfigured
    }

    func updateDisplayName(_ value: String) {
        guard let userID, let profile else { return }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else {
            feedbackMessage = "Enter a display name between 1 and 80 characters."
            return
        }
        let profileID = profile.id
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let updated = try await store.updateDisplayName(
                    trimmed,
                    profileID: profileID,
                    userID: userID
                )
                guard self.userID == userID,
                      self.profile?.id == profileID,
                      updated.revision >= (self.profile?.revision ?? 0)
                else { return }
                self.profile = updated
            } catch {
                guard self.userID == userID, self.profile?.id == profileID else { return }
                feedbackMessage = "Your display name was not changed."
            }
        }
    }

    func saveDefaultSupport(sleep: DefaultEpisodeSupport, postEpisode: DefaultEpisodeSupport) {
        guard let userID, let profileID, var settings else { return }
        settings.defaultSleepSupport = sleep
        settings.defaultPostEpisodeSupport = postEpisode
        settings.updatedAt = Date()
        settings.revision += 1
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await store.saveSettings(settings, userID: userID)
                guard self.userID == userID, self.profileID == profileID else { return }
                self.settings = settings
                feedbackMessage = "Preferences saved."
            } catch {
                guard self.userID == userID, self.profileID == profileID else { return }
                feedbackMessage = "Your preferences were not saved."
            }
        }
    }

    func setHapticsEnabled(_ enabled: Bool) {
        guard let userID, let profileID else { return }
        if var current = settings {
            current.hapticsEnabled = enabled
            current.updatedAt = Date()
            current.revision += 1
            settings = current
        }
        guard let currentSettings = settings else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await store.saveSettings(currentSettings, userID: userID)
                guard self.userID == userID, self.profileID == profileID else { return }
            } catch {
                // Ignore silent failure
            }
        }
    }

    @discardableResult
    func savePartnerCallSettings(
        sleep: DefaultEpisodeSupport,
        postEpisode: DefaultEpisodeSupport,
        partnerName: String,
        partnerPhoneNumber: String,
        hapticsEnabled: Bool? = nil
    ) async -> Bool {
        guard let userID, let profileID, var settings else { return false }
        let trimmedPhoneNumber = partnerPhoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = partnerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let contact: PartnerContact?

        if trimmedPhoneNumber.isEmpty {
            guard trimmedName.isEmpty else {
                feedbackMessage = "Add a phone number before saving the partner name."
                return false
            }
            contact = nil
        } else {
            guard let validatedContact = PartnerContact(name: trimmedName, phoneNumber: trimmedPhoneNumber) else {
                feedbackMessage = "Enter a valid phone number with 7 to 15 digits."
                return false
            }
            contact = validatedContact
        }

        settings.defaultSleepSupport = sleep
        settings.defaultPostEpisodeSupport = postEpisode
        if let hapticsEnabled {
            settings.hapticsEnabled = hapticsEnabled
        }
        settings.updatedAt = Date()
        settings.revision += 1
        do {
            try await store.savePartnerCallPreferences(settings, contact: contact, userID: userID)
            guard self.profileID == profileID, self.userID == userID else { return false }
            self.settings = settings
            updatePartnerContact(contact)
            feedbackMessage = "Preferences saved."
            return true
        } catch {
            if self.profileID == profileID, self.userID == userID {
                feedbackMessage = "Your partner call settings were not saved."
            }
            return false
        }
    }

    func manageNotifications() {
        guard !usesInstallation else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                reminderAuthorization = try await reminders.requestPermission()
                if reminderAuthorization == .denied {
                    feedbackMessage = "Notifications are off. Enable them in iOS Settings to receive sleep reminders."
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        await UIApplication.shared.open(url)
                    }
                }
            } catch {
                feedbackMessage = "Notification permission could not be requested."
            }
        }
    }

    func setBedtimeRemindersEnabled(_ enabled: Bool) {
        guard !usesInstallation else { return }
        guard let profileID, let settings, settings.profileID == profileID else { return }
        let activeUserID = userID
        Task { @MainActor [weak self] in
            await self?.applyBedtimeReminderPreference(enabled, profileID: profileID, activeUserID: activeUserID)
        }
    }

    func applyBedtimeReminderPreference(_ enabled: Bool, profileID: UUID, activeUserID: UUID?) async {
        guard !usesInstallation else { return }
        func isCurrentSession() -> Bool {
            self.profileID == profileID && userID == activeUserID && settings?.profileID == profileID
        }

        let authorization = await reminders.authorizationState()
        guard isCurrentSession() else { return }
        reminderAuthorization = authorization
        if enabled {
            guard await ensureBedtimeReminderAuthorization(authorization, isCurrentSession: isCurrentSession) else {
                return
            }
        }
        do {
            try await store.updateBedtimeRemindersEnabled(enabled, profileID: profileID)
        } catch {
            guard isCurrentSession() else { return }
            feedbackMessage = "Couldn’t save your bedtime reminder preference. "
                + "Your setting is unchanged. Please try again."
            return
        }
        guard isCurrentSession(), var activeSettings = settings else { return }
        activeSettings.bedtimeRemindersEnabled = enabled
        settings = activeSettings
        await reconcileBedtimeReminderPreference(enabled, profileID: profileID, isCurrentSession: isCurrentSession)
    }

    private func reconcileBedtimeReminderPreference(
        _ enabled: Bool,
        profileID: UUID,
        isCurrentSession: () -> Bool
    ) async {
        do {
            if enabled {
                let currentSchedules = alarmSchedules.filter { $0.profileID == profileID }
                _ = try await reminders.updateWithoutPrompt(currentSchedules)
            } else {
                try await reminders.removeAllAppCreatedAlarms()
                guard isCurrentSession() else { return }
                let remaining = await reminders.ownedPendingIdentifiers()
                guard remaining.isEmpty else { throw Phase1ActionError.persistenceFailed }
            }
            guard isCurrentSession() else { return }
            feedbackMessage = enabled ? "Bedtime reminders are on." : "Bedtime reminders are off."
        } catch {
            guard isCurrentSession() else { return }
            feedbackMessage = enabled
                ? "Bedtime reminders are on, but could not be scheduled. Try again later."
                : "Bedtime reminders are off, but some notifications could not be removed. Try again later."
        }
    }

    private func ensureBedtimeReminderAuthorization(
        _ authorization: ReminderAuthorizationState,
        isCurrentSession: () -> Bool
    ) async -> Bool {
        switch authorization {
        case .denied:
            feedbackMessage = Self.bedtimeReminderDeniedFeedback
            return false
        case .notDetermined:
            do {
                let requestedState = try await reminders.requestPermission()
                guard isCurrentSession() else { return false }
                reminderAuthorization = requestedState
                guard requestedState == .authorized || requestedState == .provisional else {
                    feedbackMessage = "Notification permission was declined. Bedtime reminders remain off."
                    return false
                }
                return true
            } catch {
                guard isCurrentSession() else { return false }
                feedbackMessage = "Notification permission could not be requested. Bedtime reminders remain off."
                return false
            }
        default:
            return true
        }
    }

    func completeMorningCheckIn() {
        alarmSnoozeTask?.cancel()
        alarmSnoozeTask = nil
        snoozeFireDate = nil
        cancelPendingSnoozeBackupNotification()
        isMorningCheckInPresented = false
        selectedTab = .home
        path = []
    }
}
