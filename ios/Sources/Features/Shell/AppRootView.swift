import SwiftUI

@MainActor
struct AppRootView: View {
    @Bindable var model: AppModel
    private let activationStore = ManualEpisodeActivationStore.live()

    @Environment(\.scenePhase) private var scenePhase
    @SceneStorage("spc.navigation.v2") private var restoredNavigation = ""

    var body: some View {
        NavigationStack(
            path: Binding(
                get: { model.path },
                set: { model.setPath($0) }
            )
        ) {
            launchContent
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let feedback = model.feedbackMessage,
                       model.launchDestination != .home,
                       model.launchDestination != .authentication,
                       model.path.isEmpty
                    {
                        AppDismissibleFeedbackBanner(message: feedback) {
                            model.clearFeedback()
                        }
                    }
                }
                .enableNativeBackGesture()
                .navigationDestination(for: AppRoute.self, destination: destination)
        }
        .font(AppTypographyRole.body)
        .tint(AppColorRole.accent)
        .onOpenURL(perform: model.openDeepLink)
        .fullScreenCover(
            isPresented: Binding(
                get: { model.isAlarmRinging || model.isMorningCheckInPresented },
                set: { presented in
                    if !presented {
                        if model.isAlarmRinging {
                            model.snoozeAlarm()
                        } else if model.isMorningCheckInPresented {
                            model.completeMorningCheckIn()
                        }
                    }
                }
            )
        ) {
            MorningAlarmFlowContainerView(model: model)
        }
        .fullScreenCover(
            isPresented: Binding(
                get: { model.isPaywallPresented },
                set: {
                    if !$0 {
                        model.dismissPaywall()
                    }
                }
            )
        ) {
            PaywallView(model: model, presentation: .inApp, sessionID: model.paywallSessionID)
                .id(model.paywallSessionID)
        }
        .task {
            model.activate(restoredState: restoredNavigation)
            attemptManualEpisodeHandoff()
        }
        .onChange(of: model.restorationValue) { _, value in
            restoredNavigation = value
        }
        .onChange(of: scenePhase) { _, phase in
            model.handleScenePhase(phase)
            if phase == .active {
                attemptManualEpisodeHandoff()
            }
        }
        .onChange(of: model.launchDestination) { _, _ in
            attemptManualEpisodeHandoff()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            attemptManualEpisodeHandoff()
        }
    }

    private func attemptManualEpisodeHandoff() {
        guard let activation = try? activationStore.firstPending(),
              model.requestSleepSessionAudioAction(activation.action ?? .startOrResume)
        else { return }
        _ = try? activationStore.consume(id: activation.id)
    }

    @ViewBuilder
    private var launchContent: some View {
        switch model.launchDestination {
        case .loading:
            ZStack {
                NightBackground()
                ProgressView("Preparing your private setup")
                    .tint(.white)
                    .foregroundStyle(.white)
            }
        case .splash:
            SplashView(continueAction: model.continueFromSplash)
        case let .introduction(page):
            FeatureIntroductionView(page: page) {
                model.advanceIntroduction(from: page)
            } skipAction: {
                model.skipIntroduction()
            }
        case .authentication:
            FigmaAuthenticationView(
                state: model.authenticationState,
                feedback: model.feedbackMessage,
                isConfigured: model.isAuthenticationConfigured,
                signIn: model.signIn
            )
        case let .question(question):
            QuestionnaireView(
                question: question,
                draft: model.questionnaireDraft,
                selectFrequency: { model.answer(frequency: $0) },
                selectFeeling: { model.answer(feeling: $0) },
                selectContext: { model.answer(context: $0) }
            )
        case .recommendedSetup:
            if let persona = model.persona {
                RecommendedSetupView(
                    persona: persona,
                    continueAction: model.continueFromRecommendedSetup
                )
            } else {
                ContentUnavailableView("Setup unavailable", systemImage: "exclamationmark.triangle")
            }
        case .personalAudio:
            PersonalAudioSetupView(model: model, isOnboarding: true)
        case .sleepSchedule:
            SleepScheduleView(model: model, isOnboarding: true)
        case .chooseYourPlan:
            PaywallView(model: model, presentation: .onboarding) {
                model.skipOnboardingPlan()
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationBarBackButtonHidden(true)
        case .home:
            AppTabShellView(model: model)
        case .recoverableError:
            AppStateView(
                title: "Local data needs attention",
                message: "Your protected local data could not be opened. Retry without replacing it.",
                systemImage: "externaldrive.badge.exclamationmark",
                actionTitle: "Try again",
                action: { model.activate(restoredState: restoredNavigation) }
            )
        }
    }

    @ViewBuilder
    private func destination(_ route: AppRoute) -> some View {
        if route == .defaultSettings {
            AppRouteDestinationView(model: model, route: route)
        } else {
            AppRouteDestinationView(model: model, route: route)
                .enableNativeBackGesture()
        }
    }
}

@MainActor
private struct AppRouteDestinationView: View {
    @Bindable var model: AppModel
    let route: AppRoute

    var body: some View {
        destinationBody
            .safeAreaInset(edge: .top, spacing: 0) {
                if let feedback = model.feedbackMessage,
                   model.path.last == route,
                   route != .audioPlayer,
                   route != .alarmHistory
                {
                    AppDismissibleFeedbackBanner(message: feedback, isSuccess: model.feedbackIsSuccess) {
                        model.clearFeedback()
                    }
                }
            }
    }

    @ViewBuilder
    private var destinationBody: some View {
        switch route {
        case .audioLibrary:
            PersonalAudioSetupView(model: model)
        case .audioPlayer:
            AudioPlayerView(model: model)
        case .curatedAudioLibrary:
            CatalogAudioLibraryView(appModel: model, service: model.catalogAudioService) {
                model.open(.audioLibrary)
            }
        case .sleepSchedule:
            SleepScheduleView(model: model)
                .toolbarColorScheme(.dark, for: .navigationBar)
                .tint(.white)
        case .alarmHistory:
            AlarmHistoryView(
                schedules: model.scheduleUIModels,
                tonightScheduleID: model.tonightScheduleID,
                hapticsEnabled: model.settings?.hapticsEnabled != false,
                onBack: dismissScheduleRoute,
                onAdd: {
                    model.beginNewSchedule()
                    model.open(.alarmScheduleEditor)
                },
                onEdit: { schedule in
                    model.editSchedule(schedule)
                    model.open(.alarmScheduleEditor)
                },
                onToggle: { schedule, enabled in
                    model.toggleScheduleUI(schedule, enabled: enabled)
                },
                onDelete: { schedule in
                    model.deleteScheduleUI(schedule)
                },
                onSelectTonight: { schedule in
                    model.setTonightSchedule(schedule)
                },
                feedbackMessage: model.feedbackMessage,
                onDismissFeedback: {
                    model.clearFeedback()
                }
            )
            .toolbar(.hidden, for: .navigationBar)
            .navigationBarBackButtonHidden(true)
        case .alarmScheduleEditor:
            AlarmScheduleEditorView(
                schedule: model.selectedScheduleUIModel,
                audioOptions: model.scheduleAudioOptions,
                hapticsEnabled: model.settings?.hapticsEnabled != false,
                onCancel: dismissScheduleRoute,
                onSave: { schedule in
                    model.saveScheduleUI(schedule, autoStartUnwind: false)
                },
                onDelete: { schedule in
                    model.deleteScheduleUI(schedule)
                    dismissScheduleRoute()
                }
            )
            .onChange(of: model.scheduleEditorSaveState) { _, newState in
                switch newState {
                case .savedLocally:
                    AppHaptics.success(hapticsEnabled: model.settings?.hapticsEnabled != false)
                case .failedLocally:
                    AppHaptics.warning(hapticsEnabled: model.settings?.hapticsEnabled != false)
                default:
                    break
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationBarBackButtonHidden(true)
        case .morningCheckIn:
            MorningCheckInView(model: model)
        case .checkInHistory:
            HistoryView(model: model)
        case .checkInDetail:
            CheckInDetailView(model: model)
        case .editQuestionnaire:
            EditQuestionnaireView(model: model)
        case .accessibility:
            AccessibilitySettingsView()
        case .dataPrivacy:
            DataPrivacyView(model: model)
        case .helpLegal:
            HelpLegalView()
        case .account:
            AccountView(model: model)
        case .editProfile:
            EditProfileView(model: model)
        case .defaultSettings:
            DefaultSupportSettingsView(model: model)
        }
    }

    private func dismissScheduleRoute() {
        guard !model.path.isEmpty else { return }
        model.setPath(Array(model.path.dropLast()))
    }
}

private struct MorningAlarmFlowContainerView: View {
    @Bindable var model: AppModel

    var body: some View {
        ZStack {
            if model.isAlarmRinging {
                AlarmRingingView(model: model)
                    .transition(.opacity)
            } else {
                MorningCheckInFlowView(model: model)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: model.isAlarmRinging)
        .interactiveDismissDisabled(true)
    }
}
