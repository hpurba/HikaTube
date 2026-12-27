import SwiftUI
import GoogleSignIn

@MainActor final class GoogleAccount: ObservableObject {
    @Published private(set) var name: String?
    @Published private(set) var photoURL: URL?
    @Published private(set) var isBusy = false
    @Published var error: String?
    @Published private(set) var revision = UUID()

    private let readScope = "https://www.googleapis.com/auth/youtube.readonly"
    private let writeScope = "https://www.googleapis.com/auth/youtube.force-ssl"

    var isSignedIn: Bool { GIDSignIn.sharedInstance.currentUser != nil }
    var isConfigured: Bool {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String else { return false }
        return id.hasSuffix(".apps.googleusercontent.com") && !id.contains("YOUR_") && !id.contains("$(")
    }

    func restore() async {
        guard isConfigured else { return }
        do {
            let user = try await GIDSignIn.sharedInstance.restorePreviousSignIn()
            name = user.profile?.name ?? "YouTube account"
            photoURL = user.profile?.imageURL(withDimension: 160)
            revision = UUID()
        } catch {
            // A fresh installation normally has no previous account. Keep the signed-out state quiet.
            name = nil
            photoURL = nil
        }
    }

    func signIn() async {
        guard isConfigured else {
            error = "Set GOOGLE_CLIENT_ID and GOOGLE_REVERSED_CLIENT_ID in Config/Local.xcconfig, then rebuild. See the iOS setup guide."
            return
        }
        guard let presenter = Self.presenter else { error = "The sign-in window could not be opened."; return }
        isBusy = true
        defer { isBusy = false }
        do {
            let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenter, hint: nil, additionalScopes: [readScope])
            guard result.user.grantedScopes?.contains(readScope) == true else {
                throw AccountError.permissionDenied
            }
            name = result.user.profile?.name ?? "YouTube account"
            photoURL = result.user.profile?.imageURL(withDimension: 160)
            error = nil
            revision = UUID()
        } catch { self.error = error.localizedDescription }
    }

    /// Broader permission is requested only for an explicit account write.
    func authorizePlaylistWrite() async throws { try await authorizeYouTubeWrite() }
    func authorizeSubscriptionWrite() async throws { try await authorizeYouTubeWrite() }

    private func authorizeYouTubeWrite() async throws {
        guard let user = GIDSignIn.sharedInstance.currentUser else { throw AccountError.signInRequired }
        guard user.grantedScopes?.contains(writeScope) != true else { return }
        guard let presenter = Self.presenter else { throw AccountError.noPresenter }
        let result = try await user.addScopes([writeScope], presenting: presenter)
        guard result.user.grantedScopes?.contains(writeScope) == true else { throw AccountError.permissionDenied }
    }

    func accessToken() async throws -> String? {
        guard let user = GIDSignIn.sharedInstance.currentUser else { return nil }
        let refreshedUser = try await user.refreshTokensIfNeeded()
        return refreshedUser.accessToken.tokenString
    }

    func signOut() {
        GIDSignIn.sharedInstance.signOut()
        name = nil
        photoURL = nil
        error = nil
        revision = UUID()
    }

    func disconnect() async {
        do {
            try await GIDSignIn.sharedInstance.disconnect()
            name = nil
            photoURL = nil
            error = nil
            revision = UUID()
        } catch { self.error = error.localizedDescription }
    }

    private static var presenter: UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var controller = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
        while let presented = controller?.presentedViewController { controller = presented }
        return controller
    }
}

enum AccountError: LocalizedError {
    case signInRequired, permissionDenied, noPresenter
    var errorDescription: String? {
        switch self {
        case .signInRequired: return "Sign in with your YouTube account in Settings first."
        case .permissionDenied: return "YouTube access was not granted. You can try signing in again."
        case .noPresenter: return "The permission window could not be opened."
        }
    }
}
