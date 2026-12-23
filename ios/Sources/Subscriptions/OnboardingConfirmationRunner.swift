import Foundation

@MainActor
final class OnboardingConfirmationRunner<Terms: Equatable> {
    enum Result: Equatable {
        case submitted
        case termsChanged
        case invalidated
        case alreadyRunning
    }

    private(set) var isRunning = false

    func confirm(
        displayedTerms: Terms,
        canSubmit: @MainActor () -> Bool,
        refresh: @MainActor () async -> Terms?,
        termsChanged: @MainActor () -> Void,
        submit: @MainActor () async -> Void
    ) async -> Result {
        guard !isRunning else { return .alreadyRunning }
        guard canSubmit() else { return .invalidated }

        isRunning = true
        defer { isRunning = false }

        guard let refreshedTerms = await refresh() else { return .invalidated }
        guard refreshedTerms == displayedTerms else {
            termsChanged()
            return .termsChanged
        }
        guard canSubmit() else { return .invalidated }

        await submit()
        return .submitted
    }
}
