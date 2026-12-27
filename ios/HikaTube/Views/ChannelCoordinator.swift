import Foundation
import Combine
import HikaTubeCore

/// Small request boundary for deterministic account, sort, and mutation races.
@MainActor protocol ChannelDataSource {
    var scopeKey: String { get }
    var isSignedIn: Bool { get }
    func channel(_ id: String) async throws -> Channel
    func channelVideos(_ id: String, order: String, pageToken: String?) async throws -> ItemList<Video>
    func channelSubscription(_ id: String) async throws -> ChannelSubscription
    func setChannelSubscription(_ id: String, subscribed: Bool) async throws -> ChannelSubscription
}

@MainActor private struct AppChannelDataSource: ChannelDataSource {
    let model: AppModel
    var scopeKey: String { "\(model.settings.revision)|\(model.account.revision)" }
    var isSignedIn: Bool { model.account.isSignedIn }
    func channel(_ id: String) async throws -> Channel { try await model.api.channel(id) }
    func channelVideos(_ id: String, order: String, pageToken: String?) async throws -> ItemList<Video> {
        try await model.api.channelVideos(id, order: order, pageToken: pageToken)
    }
    func channelSubscription(_ id: String) async throws -> ChannelSubscription {
        try await model.api.channelSubscription(id)
    }
    func setChannelSubscription(_ id: String, subscribed: Bool) async throws -> ChannelSubscription {
        try await model.api.setChannelSubscription(id, subscribed: subscribed)
    }
}

@MainActor final class ChannelCoordinator: ObservableObject {
    let channelID: String
    @Published private(set) var channel: Channel?
    @Published private(set) var pages = PaginatedItems<Video>()
    @Published private(set) var moreError: String?
    @Published private(set) var subscribed: Bool?
    @Published private(set) var subscriptionError: String?
    @Published private(set) var isUpdatingSubscription = false
    @Published private(set) var isLoadingSubscription = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var order = "recent"
    @Published private var metadataLoading = false
    @Published private var pageLoading = false
    @Published private var metadataError: String?
    @Published private var pageError: String?
    var isLoading: Bool { metadataLoading || pageLoading }
    var error: String? { pageError ?? metadataError }

    private var scopeKey: String?
    private var metadataRequest = UUID()
    private var pageRequest = UUID()
    private var subscriptionRequest = UUID()
    private var mutationRequest = UUID()

    init(channelID: String) { self.channelID = channelID }

    func load(model: AppModel) async { await load(using: AppChannelDataSource(model: model)) }
    func loadMore(model: AppModel) async { await loadMore(using: AppChannelDataSource(model: model)) }
    func setOrder(_ order: String, model: AppModel) async {
        await setOrder(order, using: AppChannelDataSource(model: model))
    }
    func toggleSubscription(model: AppModel) async {
        await toggleSubscription(using: AppChannelDataSource(model: model))
    }
    func refreshSubscription(model: AppModel) async {
        await refreshSubscription(using: AppChannelDataSource(model: model))
    }

    func load(using source: any ChannelDataSource) async {
        synchronizeScope(source)
        guard Channel.isValidID(channelID) else { pageError = "This channel is unavailable."; return }
        async let metadata: Void = loadMetadata(using: source)
        async let videos: Void = loadFirstPage(using: source)
        async let subscription: Void = refreshSubscription(using: source)
        _ = await (metadata, videos, subscription)
    }

    func setOrder(_ value: String, using source: any ChannelDataSource) async {
        guard ["recent", "popular"].contains(value), value != order else { return }
        synchronizeScope(source)
        order = value
        pages = PaginatedItems()
        await loadFirstPage(using: source)
    }

    func loadMore(using source: any ChannelDataSource) async {
        guard scopeKey == source.scopeKey, let token = pages.nextPageToken,
              !pageLoading, !isLoadingMore else { return }
        let scope = source.scopeKey
        let request = pageRequest
        let requestedOrder = order
        isLoadingMore = true
        defer { if request == pageRequest { isLoadingMore = false } }
        do {
            let result = try await source.channelVideos(channelID, order: requestedOrder, pageToken: token)
            guard isCurrent(source, scope: scope), request == pageRequest,
                  order == requestedOrder, pages.nextPageToken == token else { return }
            pages.append(result.items, nextPageToken: result.nextPageToken, requestedToken: token)
            moreError = nil
        } catch is CancellationError { }
        catch {
            guard isCurrent(source, scope: scope), request == pageRequest else { return }
            moreError = error.localizedDescription
        }
    }

    func refreshSubscription(using source: any ChannelDataSource) async {
        synchronizeScope(source)
        guard Channel.isValidID(channelID), source.isSignedIn, !isUpdatingSubscription else { return }
        let scope = source.scopeKey
        let request = UUID()
        subscriptionRequest = request
        isLoadingSubscription = true
        subscriptionError = nil
        defer { if request == subscriptionRequest { isLoadingSubscription = false } }
        do {
            let result = try await source.channelSubscription(channelID)
            guard isCurrent(source, scope: scope), request == subscriptionRequest else { return }
            guard result.channelId == channelID else { throw APIError(message: "Subscription status is unavailable.", statusCode: nil) }
            subscribed = result.subscribed
        } catch is CancellationError { }
        catch {
            guard isCurrent(source, scope: scope), request == subscriptionRequest else { return }
            subscriptionError = error.localizedDescription
        }
    }

    func toggleSubscription(using source: any ChannelDataSource) async {
        synchronizeScope(source)
        guard Channel.isValidID(channelID), source.isSignedIn, !isUpdatingSubscription else { return }
        // Unknown status never implies an unsubscribed account or authorizes a
        // write. Retry the read, then require a fresh explicit button press.
        guard let subscribed else { await refreshSubscription(using: source); return }
        let scope = source.scopeKey
        let request = UUID()
        mutationRequest = request
        subscriptionRequest = UUID() // Invalidate any read started before this write.
        isLoadingSubscription = false
        isUpdatingSubscription = true
        subscriptionError = nil
        defer { if request == mutationRequest { isUpdatingSubscription = false } }
        do {
            let result = try await source.setChannelSubscription(channelID, subscribed: !subscribed)
            guard isCurrent(source, scope: scope), request == mutationRequest else { return }
            guard result.channelId == channelID else { throw APIError(message: "Subscription status is unavailable.", statusCode: nil) }
            self.subscribed = result.subscribed
        } catch is CancellationError { }
        catch {
            guard isCurrent(source, scope: scope), request == mutationRequest else { return }
            subscriptionError = error.localizedDescription
        }
    }

    private func loadMetadata(using source: any ChannelDataSource) async {
        let scope = source.scopeKey
        let request = UUID()
        metadataRequest = request
        metadataLoading = true
        metadataError = nil
        defer { if request == metadataRequest { metadataLoading = false } }
        do {
            let result = try await source.channel(channelID)
            guard isCurrent(source, scope: scope), request == metadataRequest else { return }
            guard result.id == channelID else { throw APIError(message: "This channel is unavailable.", statusCode: nil) }
            channel = result
        } catch is CancellationError { }
        catch {
            guard isCurrent(source, scope: scope), request == metadataRequest else { return }
            metadataError = error.localizedDescription
        }
    }

    private func loadFirstPage(using source: any ChannelDataSource) async {
        guard Channel.isValidID(channelID) else { pageError = "This channel is unavailable."; return }
        let scope = source.scopeKey
        let request = UUID()
        let requestedOrder = order
        pageRequest = request
        pageLoading = true
        isLoadingMore = false
        pageError = nil
        moreError = nil
        defer { if request == pageRequest { pageLoading = false } }
        do {
            let result = try await source.channelVideos(channelID, order: requestedOrder, pageToken: nil)
            guard isCurrent(source, scope: scope), request == pageRequest, order == requestedOrder else { return }
            var replacement = PaginatedItems<Video>()
            replacement.append(result.items, nextPageToken: result.nextPageToken)
            pages = replacement
        } catch is CancellationError { }
        catch {
            guard isCurrent(source, scope: scope), request == pageRequest else { return }
            pageError = error.localizedDescription
        }
    }

    private func synchronizeScope(_ source: any ChannelDataSource) {
        guard scopeKey != source.scopeKey else { return }
        scopeKey = source.scopeKey
        metadataRequest = UUID(); pageRequest = UUID()
        subscriptionRequest = UUID(); mutationRequest = UUID()
        channel = nil; pages = PaginatedItems(); subscribed = nil
        metadataError = nil; pageError = nil; moreError = nil; subscriptionError = nil
        metadataLoading = false; pageLoading = false; isLoadingMore = false
        isUpdatingSubscription = false; isLoadingSubscription = false
    }

    private func isCurrent(_ source: any ChannelDataSource, scope: String) -> Bool {
        !Task.isCancelled && source.scopeKey == scope && scopeKey == scope
    }
}
