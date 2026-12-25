import XCTest

final class OnboardingModelStatusTests: XCTestCase {
    private let active = "parakeet-v3"
    private let other = "large-v3-turbo"

    private func resolve(_ chosen: String, _ modelState: ModelState, _ downloadState: ModelDownloadState) -> ModelState {
        OnboardingModelStatus.resolve(chosenID: chosen, activeID: active, modelState: modelState, downloadState: downloadState)
    }

    /// Regression: with the default model ready, downloading another one showed nothing at all.
    func testAlternativeModelShowsItsOwnDownloadAndFailure() throws {
        XCTAssertEqual(resolve(other, .ready, .downloading(modelID: other, progress: 0.4, purpose: .activate)), .loading(0.4))
        XCTAssertEqual(resolve(other, .ready, .cancelling(modelID: other, purpose: .activate)), .loading(nil))
        let model = try XCTUnwrap(ModelDescriptor.curated.first { $0.id != active })
        let failure = ModelDownloadFailure(model: model, purpose: .activate, error: URLError(.notConnectedToInternet))
        XCTAssertEqual(resolve(model.id, .ready, .failed(failure)), .failed(failure.message))
    }

    func testActiveModelStateIsNotShownForAnotherChoice() {
        XCTAssertEqual(resolve(other, .failed("Offline"), .idle), .idle)
        XCTAssertEqual(resolve(other, .ready, .idle), .idle, "Only the active model can be ready")
        XCTAssertEqual(resolve(other, .loading(0.2), .downloading(modelID: active, progress: 0.2, purpose: .activate)), .idle)
    }

    func testActiveModelKeepsItsOwnState() {
        XCTAssertEqual(resolve(active, .loading(0.7), .downloading(modelID: active, progress: 0.7, purpose: .activate)), .loading(0.7))
        XCTAssertEqual(resolve(active, .ready, .downloading(modelID: other, progress: 0.1, purpose: .activate)), .ready)
        XCTAssertEqual(resolve(active, .failed("Offline"), .idle), .failed("Offline"))
    }
}
