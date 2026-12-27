import Foundation

public enum BackendConnection {
    /// Simulator loopback reaches the development Mac; device loopback reaches the phone.
    public static func initialServer(saved: String?, configured: String?, simulator: Bool) -> String {
        let configured = configured.flatMap { try? URLValidation.backend($0) }
        if let saved {
            if !simulator, let current = try? URLValidation.backend(saved), isLoopback(current),
               let configured, !isLoopback(configured) {
                return origin(configured)
            }
            return saved
        }
        if let configured, simulator || !isLoopback(configured) { return origin(configured) }
        return simulator ? "http://127.0.0.1:8765" : ""
    }

    public static func validate(_ raw: String, simulator: Bool) throws -> URL {
        let url = try URLValidation.backend(raw)
        guard simulator || !isLoopback(url) else { throw ConnectionError.phoneLoopback }
        return url
    }

    public static func isLoopback(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host == "localhost." || host == "::1" { return true }
        let pieces = host.split(separator: ".")
        return pieces.count == 4 && pieces.first == "127" && pieces.allSatisfy { Int($0).map { (0...255).contains($0) } == true }
    }

    public static func networkMessage(for error: URLError) -> String {
        switch error.code {
        case .cannotFindHost, .dnsLookupFailed:
            return "The backend address could not be found. Check the backend URL and this device’s internet connection."
        case .cannotConnectToHost:
            return "The backend could not be reached. Check the backend URL and keep your Mac online with HikaTube running."
        case .timedOut:
            return "The connection to your Mac timed out. Check the backend URL and your internet connection, then try again."
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
            return "A network connection is unavailable. Check Wi-Fi or mobile data and allow HikaTube to use cellular data in iOS Settings if needed."
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return "The backend’s HTTPS certificate could not be verified. Use the exact HTTPS address configured for your backend."
        case .appTransportSecurityRequiresSecureConnection:
            return "iOS requires a secure connection to this address. Use your Mac’s configured HTTPS backend address."
        default:
            return "The connection to your Mac failed. \(error.localizedDescription)"
        }
    }

    private static func origin(_ url: URL) -> String {
        url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

public enum ConnectionError: LocalizedError {
    case phoneLoopback
    public var errorDescription: String? {
        "127.0.0.1 and localhost point to this iPhone, not your Mac. Use your Mac’s reachable HTTPS backend address."
    }
}
