#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import Foundation
import HikaTubeCore

/// Simulator-only UI fixture. Every request is intercepted; it never restores
/// Google sign-in, reads backend credentials, or contacts a real provider.
struct QueueMenuInteractionHarness: View {
    @StateObject private var fixture = QueueMenuHarnessState()
    @StateObject private var navigation = ChannelNavigation()

    var body: some View {
        QueueView()
            .environmentObject(fixture.model)
            .environmentObject(fixture.model.settings)
            .environmentObject(fixture.model.account)
            .environmentObject(fixture.model.playbackReports)
            .environmentObject(navigation)
            .preferredColorScheme(.dark)
            .tint(.white)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 4) {
                    Text(fixture.status)
                        .font(.caption2.monospaced())
                        .accessibilityIdentifier("queue-menu-harness-state")
                    Button("Fail pending save") { fixture.failPendingSave() }
                        .accessibilityIdentifier("queue-menu-harness-fail")
                }
                .padding(6).frame(maxWidth: .infinity).background(Theme.surface)
            }
            .task { await fixture.run() }
    }
}

@MainActor private final class QueueMenuHarnessState: ObservableObject {
    let model: AppModel
    private let session: URLSession
    private let suite = "QueueMenuInteraction-" + UUID().uuidString
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("QueueMenuInteraction-" + UUID().uuidString)
    private let origin = "https://queue-menu.example"
    private var heldMetadata: [String: QueueMenuHarnessProtocol] = [:]
    @Published private var metadataRequests = 0
    @Published private var unexpectedRequests = 0
    @Published private var updates = 0

    init() {
        let defaults = UserDefaults(suiteName: suite)!
        let settings = SettingsStore(defaults: defaults, configuredServer: "https://queue-menu.example",
                                     readCredential: { "" }, saveCredential: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QueueMenuHarnessProtocol.self]
        session = URLSession(configuration: configuration)
        model = AppModel(settings: settings,
                         offline: OfflineLibrary(rootURL: root, sessionConfiguration: configuration),
                         playbackDefaults: defaults)
        model.api = APIClient(settings: settings, account: model.account, session: session,
                              credential: { "ui-test-fixture" }, accessToken: { nil },
                              authorizePlaylistWrite: { throw CancellationError() },
                              authorizeSubscriptionWrite: { throw CancellationError() })
        QueueMenuHarnessProtocol.handle = { [weak self] request in self?.handle(request) }
    }

    var status: String {
        func phase(_ id: String) -> String {
            guard let transfer = model.offline.transfer(origin: origin, queueID: id) else { return "none" }
            switch transfer.phase {
            case .queued: return "queued"
            case .preparing: return "preparing"
            case .downloading: return "downloading"
            case .failed: return "failed"
            case .cancelled: return "cancelled"
            }
        }
        return "first=\(phase("menu-first")); second=\(phase("menu-second")); "
            + "metadata=\(metadataRequests); playback=\(model.playbackPresentation.hasActivePlayback ? 1 : 0); "
            + "unexpected=\(unexpectedRequests); updates=\(updates)"
    }

    func run() async {
        await model.refreshQueue()
        while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(200)) }
            catch { return }
            updates += 1
            // Exercise menus under the invalidation pressure previously caused
            // by unrelated player ticks and download progress. No media plays.
            model.objectWillChange.send()
            if updates.isMultiple(of: 5) { await model.refreshQueue() }
        }
    }

    func failPendingSave() {
        guard let transfer = model.offline.transfers.first(where: { $0.phase == .preparing }),
              let request = heldMetadata.removeValue(forKey: transfer.item.id) else { return }
        request.respond(status: 503, object: ["detail": "Fixture save failed. Retry from the menu."])
    }

    private func handle(_ request: QueueMenuHarnessProtocol) {
        guard request.request.url?.host == "queue-menu.example",
              request.request.value(forHTTPHeaderField: "Authorization") == "Bearer ui-test-fixture" else {
            unexpectedRequests += 1
            request.respond(status: 403, object: ["detail": "Unexpected fixture request"])
            return
        }
        let path = request.request.url?.path ?? ""
        if path == "/api/v1/queue", request.request.httpMethod == "GET" {
            request.respond(object: ["items": [
                item("warm-first", title: "Prepared video one"),
                item("warm-second", title: "Prepared video two"),
                item("menu-first", title: "First offline video"),
                item("menu-second", title: "Second offline video")
            ]])
        } else if path.hasSuffix("/stream-url"), path.contains("/warm-") {
            // Queue polling may warm these two tickets; no media is requested.
            request.respond(object: [
                "url": origin + path.replacingOccurrences(of: "/stream-url", with: "/stream"),
                "expires_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))
            ])
        } else if request.request.httpMethod == "GET", ["menu-first", "menu-second"].contains(request.request.url?.lastPathComponent ?? "") {
            metadataRequests += 1
            heldMetadata[request.request.url!.lastPathComponent] = request
            // Hold preparation so a UI test can distinguish preparing, queued,
            // cancelled and retry states without downloading any media.
        } else {
            unexpectedRequests += 1
            request.respond(status: 503, object: ["detail": "Unexpected fixture request"])
        }
    }

    private func item(_ id: String, title: String) -> [String: Any] {
        ["id": id, "video_id": "local_" + id, "title": title, "channel": "UI fixture",
         "status": "ready", "progress": 1,
         "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z"]
    }
}

private final class QueueMenuHarnessProtocol: URLProtocol, @unchecked Sendable {
    @MainActor static var handle: ((QueueMenuHarnessProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Task { @MainActor in Self.handle?(self) } }
    override func stopLoading() { }

    func respond(status: Int = 200, object: [String: Any]) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]),
              let data = try? JSONSerialization.data(withJSONObject: object) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
