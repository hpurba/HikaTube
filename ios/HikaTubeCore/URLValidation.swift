import Foundation

public enum InputValidationError: LocalizedError, Equatable {
    case invalidURL
    case insecureRemoteBackend
    case insecureMedia

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Enter a complete HTTP or HTTPS URL without a username, password, query, or fragment for the backend."
        case .insecureRemoteBackend: return "Use HTTPS for a remote backend. HTTP is supported only for local-network addresses."
        case .insecureMedia: return "Enter a complete HTTPS media URL without a username or password. The backend must allow its host."
        }
    }
}

public enum URLValidation {
    /// A private network is an operator-controlled deployment, not a substitute for TLS.
    public static func backend(_ raw: String) throws -> URL {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: clean),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              (parts.path.isEmpty || parts.path == "/"),
              let url = parts.url else { throw InputValidationError.invalidURL }
        if scheme == "http" && !isLocalHost(host) { throw InputValidationError.insecureRemoteBackend }
        return url
    }

    public static func media(_ raw: String) throws -> URL {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: clean),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, let url = parts.url else {
            throw InputValidationError.insecureMedia
        }
        return url
    }

    public static func isLocalHost(_ raw: String) -> Bool {
        let host = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host == "::1" || host.hasSuffix(".local") { return true }
        // RFC 4193 unique-local IPv6 and link-local IPv6.
        if host.contains(":") { return host.hasPrefix("fc") || host.hasPrefix("fd") || host.hasPrefix("fe80:") }
        let pieces = host.split(separator: ".")
        guard pieces.count == 4,
              pieces.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              pieces.allSatisfy({ $0.count == 1 || !$0.hasPrefix("0") }),
              pieces.allSatisfy({ Int($0).map { (0...255).contains($0) } == true }),
              let a = Int(pieces[0]), let b = Int(pieces[1]) else { return false }
        return a == 10 || a == 127 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) || (a == 169 && b == 254)
    }
}
