import Foundation
import HikaTubeCore

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never forward either bearer credential through an HTTP redirect.
        completionHandler(nil)
    }
}

@MainActor final class APIClient {
    private let settings: SettingsStore
    private let account: GoogleAccount
    private let session: URLSession
    private let credential: () -> String
    private let accessToken: () async throws -> String?
    private let authorizePlaylistWrite: () async throws -> Void
    private let authorizeSubscriptionWrite: () async throws -> Void
    private let requestScope: () -> RequestScope
    private let decoder: JSONDecoder
    private var streamTickets = StreamTicketCache()
    private var streamRequests: [StreamTicketCache.Key: StreamRequest] = [:]
    private var streamScope: (origin: String, revision: UUID)?

    struct RequestScope: Equatable {
        let settingsRevision: UUID
        let accountRevision: UUID
    }

    @MainActor private final class StreamRequest {
        let task: Task<StreamTicketCache.Ticket, Error>
        var waiters = 0
        var invalidated = false

        init(task: Task<StreamTicketCache.Ticket, Error>) { self.task = task }
    }

    init(settings: SettingsStore, account: GoogleAccount, session: URLSession? = nil,
         credential: @escaping () -> String = BackendCredential.read,
         accessToken: (() async throws -> String?)? = nil,
         authorizePlaylistWrite: (() async throws -> Void)? = nil,
         authorizeSubscriptionWrite: (() async throws -> Void)? = nil,
         requestScope: (() -> RequestScope)? = nil) {
        self.settings = settings
        self.account = account
        self.credential = credential
        self.accessToken = accessToken ?? { try await account.accessToken() }
        self.authorizePlaylistWrite = authorizePlaylistWrite ?? { try await account.authorizePlaylistWrite() }
        self.authorizeSubscriptionWrite = authorizeSubscriptionWrite ?? { try await account.authorizeSubscriptionWrite() }
        self.requestScope = requestScope ?? {
            RequestScope(settingsRevision: settings.revision, accountRevision: account.revision)
        }
        if let session { self.session = session }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 60
            configuration.urlCache = nil
            self.session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
        }
        decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
    }

    func checkHealth() async throws {
        _ = try await request("/healthz", authenticated: false)
        _ = try await request("/readyz", authenticated: false)
    }
    func config() async throws -> BackendConfig { try await get("/api/v1/config") }
    func recommendations(pageToken: String? = nil) async throws -> RecommendationPage {
        let scope = requestScope()
        let body: [String: Any] = pageToken.map { ["page_token": $0] } ?? [:]
        // OAuth is optional: signed-out viewers can use actual Mac-library
        // playback activity. This read never requests a TV or write grant.
        let data = try await request("/api/v1/recommendations", method: "POST", body: body,
                                     youtube: true, expectedScope: scope)
        try Task.checkCancellation()
        try requireScope(scope)
        let page: RecommendationPage
        do { page = try decoder.decode(RecommendationPage.self, from: data) }
        catch { throw APIError(message: "The recommendation response could not be read. Update the app and backend to matching versions.", statusCode: nil) }
        guard page.source == "hikatube_recommendations" else {
            throw APIError(message: "The backend returned a different recommendation source. Refresh to try again.", statusCode: nil)
        }
        return page
    }
    func subscriptionFeed(pageToken: String? = nil) async throws -> ItemList<Video> {
        let body: [String: Any] = pageToken.map { ["page_token": $0] } ?? [:]
        let data = try await request("/api/v1/experimental/youtube/subscriptions", method: "POST", body: body, youtube: true)
        do { return try decoder.decode(ItemList<Video>.self, from: data) }
        catch { throw APIError(message: "The backend response could not be read. Update the app and backend to matching versions.", statusCode: nil) }
    }
    func feed(source: String, pageToken: String? = nil) async throws -> ItemList<Video> {
        try await get("/api/v1/feed", query: pageQuery([.init(name: "source", value: source)], token: pageToken), youtube: true)
    }
    func search(_ query: String, pageToken: String? = nil) async throws -> ItemList<Video> {
        try await get("/api/v1/search", query: pageQuery([.init(name: "q", value: query)], token: pageToken), youtube: true)
    }
    func video(_ id: String) async throws -> Video { try await get("/api/v1/videos/\(segment(id))", youtube: true) }
    func channel(_ id: String) async throws -> Channel {
        try await get("/api/v1/channels/\(segment(id))", youtube: true)
    }
    func channelVideos(_ id: String, order: String = "recent", pageToken: String? = nil) async throws -> ItemList<Video> {
        try await get("/api/v1/channels/\(segment(id))/videos",
                      query: pageQuery([.init(name: "order", value: order)], token: pageToken), youtube: true)
    }
    func channelSubscription(_ id: String) async throws -> ChannelSubscription {
        try await get("/api/v1/channels/\(segment(id))/subscription", youtube: true)
    }
    func setChannelSubscription(_ id: String, subscribed: Bool) async throws -> ChannelSubscription {
        let scope = requestScope()
        try await authorizeSubscriptionWrite()
        try requireScope(scope)
        let data = try await request("/api/v1/channels/\(segment(id))/subscription",
                                     method: subscribed ? "POST" : "DELETE", youtube: true, expectedScope: scope)
        try requireScope(scope)
        do { return try decoder.decode(ChannelSubscription.self, from: data) }
        catch { throw APIError(message: "The backend response could not be read. Update the app and backend to matching versions.", statusCode: nil) }
    }
    func suggestions(_ id: String, pageToken: String? = nil) async throws -> ItemList<Video> {
        try await get("/api/v1/videos/\(segment(id))/suggestions", query: pageQuery([], token: pageToken), youtube: true)
    }
    func comments(_ id: String, pageToken: String? = nil, order: String = "relevance") async throws -> ItemList<VideoComment> {
        let scope = requestScope()
        let path = "/api/v1/videos/\(segment(id))/comments"
        let query = pageQuery([.init(name: "order", value: order)], token: pageToken)
        let data: Data
        do {
            // Public discussion must not wait for, or fail on, optional Google
            // token refresh. A keyless backend can explicitly request OAuth.
            data = try await request(path, query: query, expectedScope: scope)
        } catch let error as APIError where error.statusCode == 503 && error.code == "youtube_public_key_unavailable" {
            try requireScope(scope)
            guard let token = try await accessToken() else {
                throw APIError(message: "Sign in to load comments.", statusCode: 401, code: "youtube_auth_required")
            }
            data = try await request(path, query: query, youtubeToken: token, expectedScope: scope)
        }
        try Task.checkCancellation()
        try requireScope(scope)
        do { return try decoder.decode(ItemList<VideoComment>.self, from: data) }
        catch { throw APIError(message: "Comments could not be read. Try again.", statusCode: nil) }
    }
    func playlists() async throws -> [Playlist] {
        try await allPages("/api/v1/playlists")
    }
    func playlistItems(_ id: String, pageToken: String? = nil) async throws -> ItemList<Video> {
        try await get("/api/v1/playlists/\(segment(id))/items", query: pageQuery([], token: pageToken), youtube: true)
    }
    func save(video: String, playlist: String) async throws {
        let scope = requestScope()
        try await authorizePlaylistWrite()
        try requireScope(scope)
        _ = try await request("/api/v1/playlists/\(segment(playlist))/items", method: "POST",
                              body: ["video_id": video], youtube: true, expectedScope: scope)
    }
    func queue() async throws -> [QueueItem] {
        let result: ItemList<QueueItem> = try await get("/api/v1/queue")
        return result.items
    }
    func previewURL(_ id: String) async throws -> URL {
        let revision = settings.revision
        let origin = try backendOrigin
        let data = try await request("/api/v1/videos/\(segment(id))/preview", method: "POST", body: [:])
        try Task.checkCancellation()
        guard revision == settings.revision, try backendOrigin == origin else { throw CancellationError() }
        let ticket = try decoder.decode(StreamURL.self, from: data)
        guard let url = URL(string: ticket.url), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil,
              url.scheme?.lowercased() == "https" || URLValidation.isLocalHost(url.host ?? ""),
              let expiry = PublishedTimeFormat.date(from: ticket.expiresAt), expiry > Date() else {
            throw APIError(message: "Preview is unavailable.", statusCode: nil)
        }
        return url
    }
    func queueItem(_ id: String) async throws -> QueueItem { try await get("/api/v1/queue/\(segment(id))") }
    func reorderQueue(_ orderedIDs: [String], expectedOrigin: String) async throws -> [QueueItem] {
        guard try backendOrigin == expectedOrigin else { throw APIError(message: "Reconnect to the original Mac mini before reordering this queue.", statusCode: 409) }
        let data = try await request("/api/v1/queue/order", method: "PUT", body: ["ordered_ids": orderedIDs])
        guard try backendOrigin == expectedOrigin else { throw APIError(message: "Backend settings changed while reordering the queue.", statusCode: 409) }
        do { return try decoder.decode(ItemList<QueueItem>.self, from: data).items }
        catch { throw APIError(message: "The backend response could not be read. Update the app and backend to matching versions.", statusCode: nil) }
    }
    var backendOrigin: String {
        get throws { try URLValidation.backend(settings.server).absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
    }
    func reportPlayback(_ record: PendingPlaybackEvent, expectedServer: String) async throws -> QueueItem {
        guard try backendOrigin == expectedServer, record.server == expectedServer else {
            throw APIError(message: "Reconnect to the original Mac before syncing playback activity.", statusCode: 409)
        }
        let data = try await request("/api/v1/queue/\(segment(record.queueID))/playback", method: "POST",
                                     body: ["event": record.event.rawValue, "occurred_at": record.occurredAtISO8601])
        return try decoder.decode(QueueItem.self, from: data)
    }
    func enqueue(_ url: String) async throws -> QueueItem {
        let data = try await request("/api/v1/queue", method: "POST", body: ["url": url, "download_requested": true])
        return try decoder.decode(QueueItem.self, from: data)
    }
    func remove(_ id: String) async throws {
        let key = try streamKey(id)
        invalidateStream(key)
        defer { invalidateStream(key) }
        _ = try await request("/api/v1/queue/\(segment(id))", method: "DELETE")
    }
    func retry(_ id: String) async throws { _ = try await request("/api/v1/queue/\(segment(id))/retry", method: "POST", body: [:]) }
    func streamURL(_ id: String, fresh: Bool = false) async throws -> URL {
        try Task.checkCancellation()
        let key = try streamKey(id)
        synchronizeStreamScope(key)
        if fresh { invalidateStream(key) }
        if let cached = streamTickets.ticket(for: key) { return cached.url }

        let flight: StreamRequest
        if let existing = streamRequests[key] { flight = existing }
        else {
            let task = Task { @MainActor [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.fetchStreamTicket(key)
            }
            flight = StreamRequest(task: task)
            streamRequests[key] = flight
        }
        flight.waiters += 1
        defer {
            flight.waiters -= 1
            if flight.waiters == 0, streamRequests[key] === flight { streamRequests.removeValue(forKey: key) }
        }
        // One canceled waiter must not cancel a request shared with another watch/prewarm.
        let ticket = try await flight.task.value
        try Task.checkCancellation()
        guard !flight.invalidated else { throw CancellationError() }
        try requireStreamScope(key)
        streamTickets.insert(ticket, for: key)
        return ticket.url
    }

    /// Warm only an expiring URL; this performs no media transfer or watch/provider work.
    func warmStreamURL(_ id: String) async { _ = try? await streamURL(id) }

    private func fetchStreamTicket(_ key: StreamTicketCache.Key) async throws -> StreamTicketCache.Ticket {
        try Task.checkCancellation()
        try requireStreamScope(key)
        let data = try await request("/api/v1/queue/\(segment(key.queueID))/stream-url", method: "POST", body: [:])
        try Task.checkCancellation()
        try requireStreamScope(key)
        let stream = try decoder.decode(StreamURL.self, from: data)
        guard let url = URL(string: stream.url), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil, url.user == nil, url.password == nil else {
            throw APIError(message: "The backend returned an invalid stream URL.", statusCode: nil)
        }
        guard let expiresAt = PublishedTimeFormat.date(from: stream.expiresAt), expiresAt > Date() else {
            throw APIError(message: "The backend returned an expired or invalid stream link. Try playback again.", statusCode: nil)
        }
        return StreamTicketCache.Ticket(url: url, expiresAt: expiresAt)
    }

    private func streamKey(_ id: String) throws -> StreamTicketCache.Key {
        StreamTicketCache.Key(backendOrigin: try backendOrigin, revision: settings.revision, queueID: id)
    }

    private func requireStreamScope(_ key: StreamTicketCache.Key) throws {
        guard settings.revision == key.revision, try backendOrigin == key.backendOrigin else {
            throw APIError(message: "Backend settings changed. Try playback again on the connected Mac mini.", statusCode: 409)
        }
    }

    private func synchronizeStreamScope(_ key: StreamTicketCache.Key) {
        guard streamScope?.origin != key.backendOrigin || streamScope?.revision != key.revision else { return }
        streamTickets.removeAll()
        for request in streamRequests.values {
            request.invalidated = true
            request.task.cancel()
        }
        streamRequests.removeAll()
        streamScope = (key.backendOrigin, key.revision)
    }

    private func invalidateStream(_ key: StreamTicketCache.Key) {
        streamTickets.invalidate(key)
        if let request = streamRequests.removeValue(forKey: key) {
            request.invalidated = true
            request.task.cancel()
        }
    }
    func overview(_ id: String, generate: Bool = false) async throws -> Overview {
        let data = try await request("/api/v1/queue/\(segment(id))/overview", method: generate ? "POST" : "GET", body: generate ? [:] : nil)
        return try decoder.decode(Overview.self, from: data)
    }
    func submitTranscript(_ text: String, for id: String) async throws {
        _ = try await request("/api/v1/queue/\(segment(id))/transcript", method: "POST", body: ["text": text])
    }

    private func pageQuery(_ query: [URLQueryItem], token: String?) -> [URLQueryItem] {
        query + (token.map { [URLQueryItem(name: "page_token", value: $0)] } ?? [])
    }

    /// Playlist libraries must remain complete even when YouTube returns more than one page.
    private func allPages<T: Decodable>(_ path: String) async throws -> [T] {
        let scope = requestScope()
        var items: [T] = []
        var token: String?
        var seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            try requireScope(scope)
            let query = token.map { [URLQueryItem(name: "page_token", value: $0)] } ?? []
            let page: ItemList<T> = try await get(path, query: query, youtube: true, expectedScope: scope)
            items.append(contentsOf: page.items)
            token = page.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
            if let token, !seen.insert(token).inserted {
                throw APIError(message: "The backend returned a repeated page token. Please try again.", statusCode: nil)
            }
        } while token != nil
        return items
    }

    private func segment(_ string: String) -> String {
        string.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? string
    }

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = [], youtube: Bool = false,
                                   expectedScope: RequestScope? = nil) async throws -> T {
        let data = try await request(path, query: query, youtube: youtube, expectedScope: expectedScope)
        do { return try decoder.decode(T.self, from: data) }
        catch { throw APIError(message: "The backend response could not be read. Update the app and backend to matching versions.", statusCode: nil) }
    }

    private func request(_ path: String, method: String = "GET", query: [URLQueryItem] = [],
                         body: [String: Any]? = nil, youtube: Bool = false, authenticated: Bool = true,
                         youtubeToken: String? = nil,
                         expectedScope: RequestScope? = nil) async throws -> Data {
        // Scope every request, including browse reads. OAuth refresh may suspend
        // after capturing the destination but return a token from a new account.
        let scope = expectedScope ?? requestScope()
        let accountScoped = youtube || youtubeToken != nil || expectedScope != nil
        func requireCurrentScope() throws {
            let current = requestScope()
            guard current.settingsRevision == scope.settingsRevision,
                  !accountScoped || current.accountRevision == scope.accountRevision else {
                throw APIError(message: "Your account or connection changed. Try the action again.", statusCode: 409)
            }
        }
        let base = try BackendConnection.validate(settings.server, simulator: SettingsStore.isSimulator)
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        // URLComponents leaves plus signs literal, but form-style server query parsers read them as spaces.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw InputValidationError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if authenticated {
            let credential = credential()
            guard !credential.isEmpty else { throw APIError(message: "Add your backend access token in Settings to connect.", statusCode: 401) }
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        }
        if let token = youtubeToken {
            request.setValue(token, forHTTPHeaderField: "X-YouTube-Access-Token")
        } else if youtube, let token = try await accessToken() {
            request.setValue(token, forHTTPHeaderField: "X-YouTube-Access-Token")
        }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: URLResponse
        do {
            // Refreshing OAuth can suspend after consent and after the request
            // URL/credentials were captured. Recheck at the last synchronous
            // point before an account-scoped request is handed to URLSession.
            try Task.checkCancellation()
            try requireCurrentScope()
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code != .cancelled {
            throw APIError(message: BackendConnection.networkMessage(for: error), statusCode: nil, isTransportFailure: true)
        }
        try Task.checkCancellation()
        try requireCurrentScope()
        guard let response = response as? HTTPURLResponse else { throw APIError(message: "The backend did not return an HTTP response.", statusCode: nil) }
        guard (200...299).contains(response.statusCode) else {
            var message = "The backend request failed (HTTP \(response.statusCode))."
            var code: String?
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let detail = object["detail"] as? String { message = detail }
                else if let error = object["error"] as? String { message = error }
                else if let detail = object["detail"] as? [String: Any] {
                    if let text = detail["message"] as? String { message = text }
                    code = detail["code"] as? String
                }
            }
            if response.statusCode == 401,
               response.value(forHTTPHeaderField: "WWW-Authenticate")?.lowercased().contains("bearer") == true {
                message = "The backend access token was rejected. Check it in Settings."
            }
            throw APIError(message: message, statusCode: response.statusCode, code: code)
        }
        return data
    }

    private func requireScope(_ expected: RequestScope) throws {
        guard requestScope() == expected else {
            throw APIError(message: "Your account or connection changed. Try the action again.", statusCode: 409)
        }
    }
}
