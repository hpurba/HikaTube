import Foundation
import Combine

import Security
import HikaTubeCore

struct KeychainFailure: LocalizedError {
    let status: OSStatus
    var errorDescription: String? { "The secure credential store could not be accessed (\(status))." }
}

enum BackendCredential {
    private static let service = "app.hikatube.backend"
    private static let account = "access-token"

    static func read() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func save(_ value: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainFailure(status: status) }
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let update = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if update == errSecItemNotFound {
            let status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
            guard status == errSecSuccess else { throw KeychainFailure(status: status) }
        } else if update != errSecSuccess { throw KeychainFailure(status: update) }
    }
}

@MainActor final class SettingsStore: ObservableObject {
    @Published private(set) var server: String
    @Published private(set) var hasToken: Bool
    @Published private(set) var revision = UUID()
    private let defaults: UserDefaults
    private let saveCredential: (String) throws -> Void

    static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    init(defaults: UserDefaults = .standard,
         configuredServer: String? = Bundle.main.object(forInfoDictionaryKey: "HikaTubeDefaultBackendURL") as? String,
         readCredential: () -> String = BackendCredential.read,
         saveCredential: @escaping (String) throws -> Void = BackendCredential.save) {
        self.defaults = defaults
        self.saveCredential = saveCredential
        let initialServer = BackendConnection.initialServer(
            saved: defaults.string(forKey: "backendURL"),
            configured: configuredServer,
            simulator: Self.isSimulator
        )
        server = initialServer
        hasToken = !readCredential().isEmpty
        if !initialServer.isEmpty { defaults.set(initialServer, forKey: "backendURL") }
    }

    func save(server: String, token: String) throws {
        let validated = try BackendConnection.validate(server, simulator: Self.isSimulator)
        let cleanedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        try saveCredential(cleanedToken)
        self.server = validated.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        hasToken = !cleanedToken.isEmpty
        defaults.set(self.server, forKey: "backendURL")
        revision = UUID()
    }
}
