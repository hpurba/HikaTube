import Foundation
import Combine
import HikaTubeCore

enum WatchCommentOrder: String, CaseIterable {
    case top = "relevance"
    case newest = "time"
    var title: String { self == .top ? "Top" : "Newest" }
}

/// Discussion is optional browsing: opening a player never fetches comment pages.
/// Each visible discussion owns one first-page request and one continuation.
@MainActor final class CommentsCoordinator: ObservableObject {
    @Published private(set) var pages = PaginatedItems<VideoComment>()
    @Published private(set) var order: WatchCommentOrder = .top
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var error: String?
    @Published private(set) var moreError: String?
    private var identity: Identity?
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private var moreTask: Task<Void, Never>?

    private struct Identity: Equatable {
        let videoID: String?
        let settingsRevision: UUID
        let accountRevision: UUID
        @MainActor init(videoID: String?, model: AppModel) {
            self.videoID = videoID
            settingsRevision = model.settings.revision
            accountRevision = model.account.revision
        }
    }

    func configure(videoID: String?, model: AppModel) {
        let next = Identity(videoID: videoID, model: model)
        guard identity != next else { return }
        stop()
        if identity?.videoID != videoID { order = .top }
        identity = next
        pages = PaginatedItems()
        hasLoaded = false
        error = nil
        moreError = nil
    }

    func load(videoID: String?, model: AppModel, force: Bool = false) {
        configure(videoID: videoID, model: model)
        guard let identity, let id = identity.videoID,
              force || (!hasLoaded && !isLoading) else { return }
        stop()
        let generation = self.generation
        let order = self.order
        isLoading = true
        error = nil
        moreError = nil
        task = Task {
            defer { if self.generation == generation { isLoading = false; task = nil } }
            do {
                let page = try await model.api.comments(id, order: order.rawValue)
                guard accepts(identity, generation: generation, model: model) else { return }
                var fresh = PaginatedItems<VideoComment>()
                fresh.append(page.items, nextPageToken: page.nextPageToken)
                pages = fresh
                hasLoaded = true
            } catch {
                if accepts(identity, generation: generation, model: model) { self.error = error.localizedDescription }
            }
        }
    }

    func setOrder(_ order: WatchCommentOrder, videoID: String?, model: AppModel) {
        configure(videoID: videoID, model: model)
        guard self.order != order else { return }
        self.order = order
        pages = PaginatedItems()
        hasLoaded = false
        load(videoID: videoID, model: model, force: true)
    }

    func loadMore(videoID: String?, model: AppModel) {
        configure(videoID: videoID, model: model)
        guard let identity, let id = identity.videoID, let token = pages.nextPageToken,
              !isLoading, !isLoadingMore else { return }
        let generation = self.generation
        let order = self.order
        isLoadingMore = true
        moreError = nil
        moreTask = Task {
            defer { if self.generation == generation { isLoadingMore = false; moreTask = nil } }
            do {
                let page = try await model.api.comments(id, pageToken: token, order: order.rawValue)
                guard accepts(identity, generation: generation, model: model), pages.nextPageToken == token else { return }
                pages.append(page.items, nextPageToken: page.nextPageToken, requestedToken: token)
            } catch {
                if accepts(identity, generation: generation, model: model) { moreError = error.localizedDescription }
            }
        }
    }

    func stop() {
        generation = UUID()
        task?.cancel()
        moreTask?.cancel()
        task = nil
        moreTask = nil
        isLoading = false
        isLoadingMore = false
    }

    private func accepts(_ identity: Identity, generation: UUID, model: AppModel) -> Bool {
        !Task.isCancelled && self.generation == generation && self.identity == identity &&
            Identity(videoID: identity.videoID, model: model) == identity
    }
}
