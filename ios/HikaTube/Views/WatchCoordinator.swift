import SwiftUI
import Combine
import HikaTubeCore

/// One watch page owns one player session, including native fullscreen and autoplay.
@MainActor final class WatchCoordinator: ObservableObject {
    let fullscreen = PlayerFullscreenState()
    @Published private(set) var item: QueueItem?
    @Published private(set) var video: Video?
    @Published private(set) var session: PlayerSession?
    @Published private(set) var isOpening = true
    @Published private(set) var isLoadingStream = false
    @Published private(set) var playbackError: String?
    @Published private(set) var queueError: String?
    @Published private(set) var unsupportedReason: String?
    @Published private(set) var isAdvancing = false
    @Published private(set) var nextError: String?
    @Published var autoplayNext = true { didSet { if !autoplayNext { cancelAutomaticAdvance() } } }
    @Published private(set) var playbackQueue: PlaybackQueue?
    let comments = CommentsCoordinator()
    var commentPages: PaginatedItems<VideoComment> { comments.pages }
    var commentOrder: WatchCommentOrder { comments.order }
    var isLoadingComments: Bool { comments.isLoading }
    var commentsError: String? { comments.error }
    @Published private(set) var suggestionPages = PaginatedItems<Video>()
    @Published private(set) var isLoadingSuggestions = false
    @Published private(set) var isLoadingMoreSuggestions = false
    @Published private(set) var suggestionsError: String?
    @Published private(set) var moreSuggestionsError: String?
    @Published private(set) var isPlayingOffline = false
    @Published private(set) var savedOverview: String?
    private(set) var origin: String?
    private let initialOfflineID: UUID?
    private var runGeneration = UUID()
    private var streamGeneration = UUID()
    private var contextGeneration = UUID()
    private var attemptedStreamID: String?
    private var contextVideoID: String?
    private var sessionChanges: AnyCancellable?
    private var completionChanges: AnyCancellable?
    private var commentsChanges: AnyCancellable?
    private var fullscreenChanges: AnyCancellable?
    private var observedCompletionCount = 0
    private var contextTask: Task<Void, Never>?
    private var suggestionsTask: Task<Void, Never>?
    private var moreSuggestionsTask: Task<Void, Never>?
    private var suggestionsGeneration = UUID()
    private var suggestionsVideoID: String?
    private var hasLoadedSuggestions = false
    private var advanceTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var downloadRetryTask: Task<Void, Never>?
    private var localAccessTask: Task<Void, Never>?
    private var isActive = false

    init(video: Video? = nil, item: QueueItem? = nil) {
        self.video = video
        self.item = item
        initialOfflineID = nil
        observeViewState()
    }

    init(offline: OfflineVideo) {
        initialOfflineID = offline.id
        origin = offline.origin
        item = offline.queueItem
        video = offline.video
        savedOverview = offline.overview
        observeViewState()
    }

    private func observeViewState() {
        commentsChanges = comments.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        fullscreenChanges = fullscreen.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var title: String { video?.title ?? item?.title ?? "Video" }
    var channel: String { video?.channel ?? item?.channel ?? "Private video" }
    var youtubeID: String? {
        if let id = item?.videoId { return id.hasPrefix("local_") ? nil : id }
        return video?.id
    }

    func run(model: AppModel) async {
        guard !Task.isCancelled else { return }
        let generation = UUID()
        runGeneration = generation
        isActive = true
        do {
            model.offline.purgeExpired()
            if let initialOfflineID, session == nil {
                guard let saved = model.offline.entry(id: initialOfflineID) else { throw OfflineStorageError.expired }
                item = saved.queueItem
                video = saved.video
                savedOverview = saved.overview
            } else if initialOfflineID == nil {
                let currentOrigin = try model.api.backendOrigin
                if origin == nil { origin = currentOrigin }
                try requireOriginalOrigin(model)
                if item == nil, let video {
                    if let saved = model.offline.entry(origin: currentOrigin, videoID: video.id) {
                        item = saved.queueItem
                        savedOverview = saved.overview
                    } else if model.queueOrigin == currentOrigin, let existing = model.queue.first(where: { $0.videoId == video.id }) { item = existing }
                    else if model.isConnected, model.configuration?.capabilities.youtubeDownloads == true, let url = video.watchURL {
                        let prepared = try await model.startDownload(url.absoluteString)
                        guard !Task.isCancelled, runGeneration == generation else { return }
                        try requireOriginalOrigin(model)
                        item = prepared
                    } else {
                        unsupportedReason = model.isConnected ? "This backend cannot prepare this YouTube video. You can open it in YouTube." : "Connect your Mac mini in Settings to prepare this video."
                    }
                }
            }
            guard !Task.isCancelled, runGeneration == generation else { return }
            isOpening = false
            guard let initial = item else { startContext(model: model); return }
            // Start a ready/local file before any metadata, overview, or queue GET.
            if initial.status == .ready, session == nil { await loadStream(initial, model: model) }
            else if isPlayingOffline, let origin {
                guard let saved = model.offline.entry(origin: origin, queueID: initial.id) else {
                    let message = "This iPhone copy expired or was removed. Save it again from the Mac mini if it is still available."
                    localAccessTask?.cancel()
                    session?.stop(error: message)
                    playbackError = message
                    return
                }
                monitorLocalAccess(saved, model: model)
            }
            guard !Task.isCancelled, runGeneration == generation else { return }
            startContext(model: model)
            if canContactOriginal(model) { model.requestOverview(for: initial.id) }
            while !Task.isCancelled, runGeneration == generation {
                if !isPlayingOffline || canContactOriginal(model) {
                    do {
                        try requireOriginalOrigin(model)
                        let currentID = item?.id ?? initial.id
                        let refreshed = try await model.api.queueItem(currentID)
                        guard !Task.isCancelled, runGeneration == generation else { return }
                        if item?.id != currentID { continue }
                        try requireOriginalOrigin(model)
                        if let origin { model.offline.reconcile([refreshed], origin: origin) }
                        if !isPlayingOffline { item = refreshed }
                        queueError = nil
                        if refreshed.status == .ready, session == nil, attemptedStreamID != refreshed.id { await loadStream(refreshed, model: model) }
                        await model.refreshOverview(currentID)
                    } catch {
                        if Task.isCancelled || runGeneration != generation { return }
                        if !isPlayingOffline { queueError = error.localizedDescription }
                    }
                }
                do { try await Task.sleep(for: .seconds(item?.isActive == true ? 2 : 5)) }
                catch { return }
            }
        } catch {
            guard !Task.isCancelled, runGeneration == generation else { return }
            isOpening = false
            playbackError = error.localizedDescription
        }
    }

    func canContactOriginal(_ model: AppModel) -> Bool {
        origin != nil && (try? model.api.backendOrigin) == origin && model.isConnected && model.queueError == nil
    }

    func stop() {
        fullscreen.updateLayout(landscape: false, minimized: true)
        isActive = false
        retryTask?.cancel()
        downloadRetryTask?.cancel()
        localAccessTask?.cancel()
        runGeneration = UUID()
        streamGeneration = UUID()
        contextGeneration = UUID()
        contextTask?.cancel()
        contextVideoID = nil
        suggestionsTask?.cancel()
        moreSuggestionsTask?.cancel()
        suggestionsGeneration = UUID()
        hasLoadedSuggestions = false
        isLoadingSuggestions = false
        isLoadingMoreSuggestions = false
        comments.stop()
        advanceTask?.cancel()
        session?.stop()
        session?.player.replaceCurrentItem(with: nil)
        sessionChanges?.cancel()
        sessionChanges = nil
        completionChanges?.cancel()
        completionChanges = nil
        session = nil
        attemptedStreamID = nil
        isLoadingStream = false
        isAdvancing = false
    }

    func retryPlayback(model: AppModel) {
        guard isActive, let item, item.status == .ready else { return }
        let generation = runGeneration
        retryTask?.cancel()
        retryTask = Task {
            guard !Task.isCancelled, isActive, runGeneration == generation, self.item?.id == item.id else { return }
            await loadStream(item, model: model, fresh: true)
        }
    }

    func retryDownload(model: AppModel) {
        guard isActive, let item else { return }
        let generation = runGeneration
        downloadRetryTask?.cancel()
        downloadRetryTask = Task {
            do {
                guard !Task.isCancelled, isActive, runGeneration == generation, self.item?.id == item.id else { return }
                try requireOriginalOrigin(model)
                try await model.api.retry(item.id)
                guard !Task.isCancelled, isActive, runGeneration == generation, self.item?.id == item.id else { return }
                try requireOriginalOrigin(model)
                let refreshed = try await model.api.queueItem(item.id)
                guard !Task.isCancelled, isActive, runGeneration == generation, self.item?.id == item.id else { return }
                try requireOriginalOrigin(model)
                self.item = refreshed
                attemptedStreamID = nil
                queueError = nil
                model.requestOverview(for: item.id, retry: true)
                await model.refreshQueue()
            } catch {
                if !Task.isCancelled, isActive, runGeneration == generation { queueError = error.localizedDescription }
            }
        }
    }

    private func loadStream(_ item: QueueItem, model: AppModel, fresh: Bool = false) async {
        guard isActive, !Task.isCancelled, !isLoadingStream else { return }
        let generation = UUID()
        streamGeneration = generation
        attemptedStreamID = item.id
        isLoadingStream = true
        playbackError = nil
        defer { if streamGeneration == generation { isLoadingStream = false } }
        do {
            let (url, saved) = try await playbackURL(for: item, model: model, fresh: fresh)
            guard !Task.isCancelled, isActive, streamGeneration == generation, self.item?.id == item.id else { return }
            guard let origin else { return }
            isPlayingOffline = saved != nil
            savedOverview = saved?.overview
            monitorLocalAccess(saved, model: model)
            if let saved { video = saved.video ?? video }
            let report: (PlaybackEvent) -> Void = { event in
                model.recordPlayback(queueID: item.id, event: event, origin: origin)
            }
            if let session { session.replace(url: url, reportPlayback: report) }
            else {
                let created = PlayerSession(url: url, reportPlayback: report)
                session = created
                observedCompletionCount = 0
                // Only control changes need to redraw the watch page. The native
                // player and diagnostics observe session timing directly.
                sessionChanges = Publishers.CombineLatest4(created.$isPlaying, created.$isReady,
                                                            created.$canFastForward, created.$selectedSpeed)
                    .removeDuplicates { $0 == $1 }
                    .dropFirst()
                    .sink { [weak self] _ in self?.objectWillChange.send() }
                completionChanges = created.$completedVideoCount.removeDuplicates().dropFirst().sink { [weak self, weak created, weak model] count in
                    Task { @MainActor [weak self, weak created, weak model] in
                        guard let self, let created, let model, self.isActive,
                              self.session === created,
                              count > self.observedCompletionCount else { return }
                        self.observedCompletionCount = count
                        if self.autoplayNext { self.playNext(model: model, automatic: true) }
                    }
                }
                created.start()
            }
            if playbackQueue == nil {
                let remote = model.queueOrigin == origin ? model.queue.filter { $0.status == .ready }.map(\.id) : []
                let local = model.offline.availableEntries.filter { $0.origin == origin }.map(\.queueID)
                playbackQueue = PlaybackQueue(currentID: item.id, downloadedIDs: remote + local)
            }
        } catch {
            if !Task.isCancelled, streamGeneration == generation { playbackError = error.localizedDescription }
        }
    }

    private func playbackURL(for item: QueueItem, model: AppModel, fresh: Bool = false) async throws -> (URL, OfflineVideo?) {
        if let origin, let saved = model.offline.entry(origin: origin, queueID: item.id) {
            return (try model.offline.fileURL(for: saved), saved)
        }
        try requireOriginalOrigin(model)
        let url = try await model.api.streamURL(item.id, fresh: fresh)
        try requireOriginalOrigin(model)
        return (url, nil)
    }

    private func monitorLocalAccess(_ saved: OfflineVideo?, model: AppModel) {
        localAccessTask?.cancel()
        guard let saved else { localAccessTask = nil; return }
        let generation = runGeneration
        localAccessTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isActive, self.runGeneration == generation,
                      self.isPlayingOffline, self.item?.id == saved.queueID else { return }
                model.offline.purgeExpired()
                guard let current = model.offline.entry(id: saved.id), (try? model.offline.fileURL(for: current)) != nil else {
                    let message = "This iPhone copy expired or was removed. Save it again from the Mac mini if it is still available."
                    self.session?.stop(error: message)
                    self.playbackError = message
                    return
                }
                if self.savedOverview != current.overview { self.savedOverview = current.overview }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    func playNext(model: AppModel, automatic: Bool = false) {
        guard isActive, !isAdvancing, playbackQueue?.nextID != nil, !automatic || autoplayNext else { return }
        let generation = runGeneration
        isAdvancing = true
        nextError = nil
        advanceTask = Task {
            defer { if runGeneration == generation { isAdvancing = false } }
            while let id = playbackQueue?.nextID {
                do {
                    guard !Task.isCancelled, isActive, runGeneration == generation, !automatic || autoplayNext else { return }
                    let next: QueueItem
                    if let origin, let saved = model.offline.entry(origin: origin, queueID: id) { next = saved.queueItem }
                    else {
                        if !canContactOriginal(model) { playbackQueue?.advance(); continue }
                        try requireOriginalOrigin(model)
                        next = try await model.api.queueItem(id)
                        try requireOriginalOrigin(model)
                    }
                    guard !Task.isCancelled, isActive, runGeneration == generation, !automatic || autoplayNext else { return }
                    if next.status != .ready { playbackQueue?.advance(); continue }
                    let (url, saved) = try await playbackURL(for: next, model: model)
                    guard !Task.isCancelled, isActive, runGeneration == generation, !automatic || autoplayNext else { return }
                    guard let origin, let session else { return }
                    playbackQueue?.advance()
                    item = next
                    video = saved?.video
                    isPlayingOffline = saved != nil
                    savedOverview = saved?.overview
                    monitorLocalAccess(saved, model: model)
                    queueError = nil
                    playbackError = nil
                    attemptedStreamID = id
                    session.replace(url: url) { event in model.recordPlayback(queueID: id, event: event, origin: origin) }
                    if canContactOriginal(model) { model.requestOverview(for: id) }
                    startContext(model: model)
                    return
                } catch {
                    if Task.isCancelled || !isActive || runGeneration != generation { return }
                    if (error as? APIError)?.statusCode == 404 { playbackQueue?.advance(); continue }
                    nextError = error.localizedDescription
                    return
                }
            }
        }
    }

    func cancelAutomaticAdvance() { advanceTask?.cancel() }

    func loadComments(model: AppModel) { comments.load(videoID: youtubeID, model: model) }

    func retryComments(model: AppModel) { comments.load(videoID: youtubeID, model: model, force: true) }

    func setCommentOrder(_ order: WatchCommentOrder, model: AppModel) {
        comments.setOrder(order, videoID: youtubeID, model: model)
    }

    private func startContext(model: AppModel) {
        resetSuggestionsForCurrentVideo()
        comments.configure(videoID: youtubeID, model: model)
        guard let id = youtubeID else {
            contextTask?.cancel()
            contextGeneration = UUID()
            contextVideoID = nil
            return
        }
        if !canContactOriginal(model) {
            contextTask?.cancel()
            contextGeneration = UUID()
            contextVideoID = nil
            return
        }
        guard contextVideoID != id else { return }
        contextVideoID = id
        contextTask?.cancel()
        let generation = UUID()
        contextGeneration = generation
        contextTask = Task { await loadMetadata(id: id, generation: generation, model: model) }
    }

    private func loadMetadata(id: String, generation: UUID, model: AppModel) async {
        do {
            try requireOriginalOrigin(model)
            let result = try await model.api.video(id)
            guard !Task.isCancelled, contextGeneration == generation else { return }
            try requireOriginalOrigin(model)
            video = result
        } catch { /* Existing real title/channel metadata remains usable. */ }
    }

    func loadMoreComments(model: AppModel) {
        comments.loadMore(videoID: youtubeID, model: model)
    }

    /// Optional watch-page browsing is started by the visible suggestions section.
    /// It never prepares a download, changes the queue, or waits on playback.
    func loadSuggestions(model: AppModel, force: Bool = false) {
        guard isActive else { return }
        resetSuggestionsForCurrentVideo()
        guard let id = youtubeID, !isLoadingSuggestions,
              force || !hasLoadedSuggestions else { return }
        hasLoadedSuggestions = true
        guard canContactOriginal(model) else {
            suggestionsError = "Connect to your Mac to load suggestions."
            return
        }
        suggestionsTask?.cancel()
        moreSuggestionsTask?.cancel()
        let generation = UUID()
        suggestionsGeneration = generation
        isLoadingSuggestions = true
        isLoadingMoreSuggestions = false
        suggestionsError = nil
        moreSuggestionsError = nil
        suggestionsTask = Task {
            defer { if suggestionsGeneration == generation { isLoadingSuggestions = false } }
            do {
                try requireOriginalOrigin(model)
                let page = try await model.api.suggestions(id)
                guard !Task.isCancelled, isActive, suggestionsGeneration == generation, youtubeID == id else { return }
                try requireOriginalOrigin(model)
                var pages = PaginatedItems<Video>()
                pages.append(page.items.filter { $0.id != id }, nextPageToken: page.nextPageToken)
                suggestionPages = pages
            } catch {
                if !Task.isCancelled, isActive, suggestionsGeneration == generation {
                    suggestionsError = error.localizedDescription
                }
            }
        }
    }

    func loadMoreSuggestions(model: AppModel) {
        guard isActive, let id = youtubeID, let token = suggestionPages.nextPageToken,
              !isLoadingSuggestions, !isLoadingMoreSuggestions else { return }
        let generation = suggestionsGeneration
        isLoadingMoreSuggestions = true
        moreSuggestionsError = nil
        moreSuggestionsTask = Task {
            defer { if suggestionsGeneration == generation { isLoadingMoreSuggestions = false } }
            do {
                try requireOriginalOrigin(model)
                let page = try await model.api.suggestions(id, pageToken: token)
                guard !Task.isCancelled, isActive, suggestionsGeneration == generation,
                      youtubeID == id, suggestionPages.nextPageToken == token else { return }
                try requireOriginalOrigin(model)
                suggestionPages.append(page.items.filter { $0.id != id }, nextPageToken: page.nextPageToken, requestedToken: token)
            } catch {
                if !Task.isCancelled, isActive, suggestionsGeneration == generation {
                    moreSuggestionsError = error.localizedDescription
                }
            }
        }
    }

    private func resetSuggestionsForCurrentVideo() {
        guard suggestionsVideoID != youtubeID else { return }
        suggestionsTask?.cancel()
        moreSuggestionsTask?.cancel()
        suggestionsGeneration = UUID()
        suggestionsVideoID = youtubeID
        hasLoadedSuggestions = false
        suggestionPages = PaginatedItems()
        suggestionsError = nil
        moreSuggestionsError = nil
        isLoadingSuggestions = false
        isLoadingMoreSuggestions = false
    }

    private func requireOriginalOrigin(_ model: AppModel) throws {
        guard let origin, try model.api.backendOrigin == origin else {
            throw APIError(message: "Reconnect to the original Mac mini to continue this watch session.", statusCode: 409)
        }
    }
}
