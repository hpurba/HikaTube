import Foundation
import XCTest
@testable import HikaTubeCore

final class PlaybackDeliveryRetryTests: XCTestCase {
    func testWrappedOfflineAndTimeoutFailuresRemainRetryable() {
        for code in [URLError.Code.notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotConnectToHost] {
            let network = URLError(code)
            let wrapped = APIError(message: network.localizedDescription, statusCode: nil, isTransportFailure: true)
            XCTAssertTrue(PlaybackDeliveryRetryPolicy.shouldRetry(wrapped), "Wrapped \(code) must remain eligible after reconnecting")
            XCTAssertTrue(PlaybackDeliveryRetryPolicy.shouldRetry(network))
        }
    }

    func testMissingHTTPStatusDoesNotMakeConfigurationOrDecodeErrorsTransient() {
        let configuration = APIError(message: "Reconnect to the original Mac", statusCode: nil)
        let decoding = APIError(message: "The backend response could not be read", statusCode: nil)
        XCTAssertFalse(configuration.isTransportFailure)
        XCTAssertFalse(PlaybackDeliveryRetryPolicy.shouldRetry(configuration))
        XCTAssertFalse(PlaybackDeliveryRetryPolicy.shouldRetry(decoding))
        XCTAssertFalse(PlaybackDeliveryRetryPolicy.shouldRetry(InputValidationError.invalidURL))
    }

    func testHTTPRetriesKeepAuthenticationAndPermanentFailuresBlocked() {
        for status in [408, 429, 500, 502, 503, 504] {
            XCTAssertTrue(PlaybackDeliveryRetryPolicy.shouldRetry(APIError(message: "Retry later", statusCode: status)))
        }
        for status in [400, 401, 403, 404, 409, 422] {
            XCTAssertFalse(PlaybackDeliveryRetryPolicy.shouldRetry(APIError(message: "Action required", statusCode: status)))
        }
    }

    func testCancellationDoesNotTriggerAutomaticDeliveryRetries() {
        XCTAssertFalse(PlaybackDeliveryRetryPolicy.shouldRetry(URLError(.cancelled)))
        XCTAssertFalse(PlaybackDeliveryRetryPolicy.shouldRetry(CancellationError()))
    }
}
