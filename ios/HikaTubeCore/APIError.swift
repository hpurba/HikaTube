import Foundation

/// Distinguishes a failed connection from validation, decoding, and HTTP errors.
/// A missing status code alone must never make an error retryable.
public struct APIError: LocalizedError, Sendable {
    public let message: String
    public let statusCode: Int?
    public let isTransportFailure: Bool
    public let code: String?

    public init(message: String, statusCode: Int?, isTransportFailure: Bool = false, code: String? = nil) {
        self.message = message
        self.statusCode = statusCode
        self.isTransportFailure = isTransportFailure
        self.code = code
    }

    public var errorDescription: String? { message }
}

public enum PlaybackDeliveryRetryPolicy {
    public static func shouldRetry(_ error: Error) -> Bool {
        if let transport = error as? URLError { return transport.code != .cancelled }
        guard let api = error as? APIError else { return false }
        if api.isTransportFailure { return true }
        guard let status = api.statusCode else { return false }
        return status == 408 || status == 429 || (500...599).contains(status)
    }
}
