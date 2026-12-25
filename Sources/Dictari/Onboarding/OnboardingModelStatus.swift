import Foundation

/// What the model step shows for the model picked on it. The coordinator reports the active model
/// in `modelState` and a model that is being fetched to replace it only in `modelDownloadState`,
/// so reading the first alone left the download of an alternative without bar or error.
enum OnboardingModelStatus {
    static func resolve(
        chosenID: String, activeID: String, modelState: ModelState, downloadState: ModelDownloadState
    ) -> ModelState {
        if chosenID == activeID { return modelState }
        // Another model's state, the active one's failure included, says nothing about this one.
        guard downloadState.modelID == chosenID else { return .idle }
        switch downloadState {
        case .idle: return .idle
        case .downloading(_, let progress, _): return .loading(progress)
        case .cancelling: return .loading(nil)
        case .failed(let failure): return .failed(failure.message)
        }
    }
}
