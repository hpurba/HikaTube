import SwiftUI
import HikaTubeCore
import SafariServices

struct FeedView: View {
    private enum FeedSelection: String { case forYou, subscriptions, popular }
    private static let scrollTopID = "feed-scroll-top"
    let scrollToTopRequest: Int
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var account: GoogleAccount
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var preview = FeedPreviewPlayback.shared
    @AppStorage("feedPreviewMode") private var previewMode = "wifi"
    @State private var previewOwner = UUID()
    @State private var previewFrames: [String: CGRect] = [:]
    @State private var previewViewport = CGRect.zero
    @State private var previewCandidate: String?
    @State private var isOnScreen = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var videos: [Video] = []
    @State private var isLoading = false
    @State private var error: String?
    @State private var nextPageToken: String?
    @State private var isLoadingMore = false
    @State private var paginationError: String?
    @State private var needsRecommendationRefresh = false
    @State private var showYouTubeHome = false
    @State private var showFeedInfo = false
    @State private var openSettingsAfterFeedInfo = false
    @State private var openYouTubeAfterFeedInfo = false
    @State private var selectedFeed: FeedSelection = .forYou
    @AppStorage("preferOfficialSubscriptions") private var prefersOfficialSubscriptions = false
    @State private var resolvedSource: BrowseFeedSource?
    @State private var fallbackReason: String?
    @State private var recommendationPage: RecommendationPage?
    @State private var loadedIdentity: String?
    @State private var hasLoaded = false
    @State private var seenPageTokens = Set<String>()
    @State private var loadGeneration = UUID()

    private var isSubscriptions: Bool { selectedFeed == .subscriptions }
    private var cleanQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var homeAvailable: Bool { model.configuration?.capabilities.experimentalHomeFeed == true }
    private var requestedSource: BrowseFeedSource {
        if isSubscriptions { return homeAvailable && !prefersOfficialSubscriptions ? .subscriptionsTV : .subscriptions }
        return selectedFeed == .forYou ? .recommendations : .popular
    }
    private var displayedSource: BrowseFeedSource { resolvedSource ?? requestedSource }
    private var sourceDescription: String {
        switch displayedSource {
        case .recommendations: return "Recommended by HikaTube"
        case .popular: return "Popular on YouTube"
        case .subscriptionsTV: return "Subscriptions · YouTube TV"
        case .subscriptions: return "Recent uploads · YouTube API"
        }
    }
    private var identity: String {
        "\(selectedFeed.rawValue)|\(homeAvailable)|\(prefersOfficialSubscriptions)|\(cleanQuery)|\(settings.revision)|\(account.revision)|\(model.isConnected)"
    }

    private var feedContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    Color.clear
                        .frame(height: 0)
                        .id(Self.scrollTopID)
                    if cleanQuery.isEmpty { heading }
                    if !settings.hasToken {
                        EmptyState(icon: "play.rectangle", title: "Welcome to HikaTube",
                                   message: "Connect your Mac to start watching.", action: "Get started") { model.showSettings = true }
                    } else if isSubscriptions && !account.isSignedIn && cleanQuery.isEmpty {
                        EmptyState(icon: "person.crop.circle", title: "Your subscriptions",
                                   message: "Sign in to see videos from your channels.", action: "Sign in") { model.showSettings = true }
                    } else if isLoading && videos.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 80).accessibilityLabel("Loading videos")
                    } else if let error, videos.isEmpty {
                        if cleanQuery.isEmpty && requestedSource == .recommendations {
                            EmptyState(icon: "person.crop.rectangle", title: "Can’t load For you",
                                       message: "Check your connection and try again.", action: "Retry") { Task { await load() } }
                            Button("Connection settings") { model.showSettings = true }
                                .frame(maxWidth: .infinity).font(.subheadline)
                        } else {
                            EmptyState(icon: "wifi.exclamationmark", title: "Can’t load videos", message: error,
                                       action: "Retry") { Task { await load() } }
                            Button("Connection settings") { model.showSettings = true }
                                .frame(maxWidth: .infinity).font(.subheadline)
                        }
                    } else if videos.isEmpty && cleanQuery.isEmpty && displayedSource == .recommendations && nextPageToken == nil {
                        recommendationsEmptyState
                    } else if videos.isEmpty {
                        EmptyState(icon: cleanQuery.isEmpty ? "play.rectangle" : "magnifyingglass",
                                   title: nextPageToken != nil ? "More videos available" : cleanQuery.isEmpty ? "No videos yet" : "No results",
                                   message: nextPageToken != nil ? "Continue to the next page." : cleanQuery.isEmpty ? "Pull down to refresh." : "Try another title or channel.")
                    } else {
                        if let error {
                            HStack {
                                Text("Couldn’t refresh. Your videos are still here.").font(.caption).foregroundStyle(Theme.muted)
                                Spacer()
                                Button("Retry") { Task { await load() } }.font(.caption.weight(.semibold))
                            }.padding(.horizontal, 16).accessibilityHint(error)
                        }
                        ForEach(Array(videos.enumerated()), id: \.element.id) { index, video in
                            VideoCardLink(video: video)
                                .onAppear {
                                    guard FeedPagination.shouldPrefetch(visibleIndex: index, itemCount: videos.count),
                                          nextPageToken != nil, paginationError == nil else { return }
                                    Task { await loadMore() }
                                }
                        }
                    }
                    if let paginationError {
                        VStack(spacing: 8) {
                            Text(paginationError).font(.caption).foregroundStyle(Theme.muted)
                            Button(needsRecommendationRefresh ? "Refresh feed" : "Retry") {
                                Task { if needsRecommendationRefresh { await load() } else { await loadMore() } }
                            }
                        }.frame(maxWidth: .infinity).padding(.horizontal, 16)
                    } else if nextPageToken != nil {
                        Button { Task { await loadMore() } } label: {
                            HStack {
                                Spacer()
                                if isLoadingMore { ProgressView() } else { Text("Show more") }
                                Spacer()
                            }.frame(minHeight: 44)
                        }.disabled(isLoadingMore || isLoading)
                    }
                }
                .padding(.top, 6).padding(.bottom, 24)
                .frame(maxWidth: 700)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: scrollToTopRequest) { _, _ in
                searchFocused = false
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                    proxy.scrollTo(Self.scrollTopID, anchor: .top)
                }
            }
        }
    }

    private var monitoredFeed: some View {
        feedContent
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: FeedPreviewViewport.self, value: geometry.frame(in: .global))
                }
            }
            .environment(\.feedPreviewOwner, isOnScreen ? previewOwner : nil)
            .onPreferenceChange(FeedPreviewFrames.self) { previewFrames = $0; updatePreview() }
            .onPreferenceChange(FeedPreviewViewport.self) { previewViewport = $0; updatePreview() }
            .onAppear { isOnScreen = true; updatePreview() }
            .onDisappear { isOnScreen = false; preview.stop(owner: previewOwner) }
            .onChange(of: videos.map(\.id)) { _, _ in updatePreview() }
            .onChange(of: scenePhase) { _, _ in updatePreview() }
            .onChange(of: previewMode) { _, _ in preview.stop(owner: previewOwner); updatePreview() }
            .onChange(of: preview.suspensionRevision) { _, _ in updatePreview() }
            .onChange(of: preview.networkRevision) { _, _ in updatePreview() }
            .onChange(of: reduceMotion) { _, _ in updatePreview() }
            .onChange(of: model.playbackPresentation.hasActivePlayback) { _, _ in updatePreview() }
            .onChange(of: model.showSettings) { _, _ in updatePreview() }
            .onChange(of: model.showAddQueue) { _, _ in updatePreview() }
            .onChange(of: showYouTubeHome) { _, _ in updatePreview() }
            .onChange(of: model.isConnected) { _, _ in updatePreview() }
            .onChange(of: showFeedInfo) { _, _ in updatePreview() }
            .onChange(of: settings.revision) { _, _ in updatePreview() }
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in updatePreview() }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchBar
                monitoredFeed
                    .scrollDismissesKeyboard(.interactively)
            }
            .background(Theme.background)
            .modifier(ChannelNavigationDestination(tab: 0))
            .toolbar(.hidden, for: .navigationBar)
            .fullScreenCover(isPresented: $showYouTubeHome) { YouTubeHomeBrowser().ignoresSafeArea() }
            .sheet(isPresented: $showFeedInfo, onDismiss: {
                if openSettingsAfterFeedInfo {
                    openSettingsAfterFeedInfo = false
                    model.showSettings = true
                } else if openYouTubeAfterFeedInfo {
                    openYouTubeAfterFeedInfo = false
                    showYouTubeHome = true
                }
            }) { feedInfo }
            .refreshable { await load() }
            .task(id: identity) { await reloadForIdentity() }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.muted).accessibilityHidden(true)
                TextField("Search YouTube", text: $query)
                    .focused($searchFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { searchFocused = false }
                    .accessibilityLabel("Search YouTube")
                if !query.isEmpty {
                    Button { query = ""; searchFocused = true } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Theme.muted)
                            .frame(width: 44, height: 44)
                    }.accessibilityLabel("Clear search")
                }
            }
            .padding(.leading, 14).padding(.trailing, query.isEmpty ? 14 : 0)
            .frame(minHeight: 44)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
            if searchFocused {
                Button("Cancel") { query = ""; searchFocused = false }
                    .font(.subheadline).frame(minHeight: 44)
            }
        }
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 10)
        .frame(maxWidth: 700).frame(maxWidth: .infinity)
    }

    @MainActor private func reloadForIdentity() async {
        let requestedIdentity = identity
        preview.stop(owner: previewOwner)
        previewCandidate = nil
        guard loadedIdentity != identity || !hasLoaded else { updatePreview(); return }
        if !cleanQuery.isEmpty {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        }
        guard !Task.isCancelled, requestedIdentity == identity else { return }
        await load()
        updatePreview()
    }

    private func updatePreview() {
        guard isOnScreen, loadedIdentity == identity, hasLoaded,
              scenePhase == .active, !reduceMotion, model.isConnected,
              !model.playbackPresentation.hasActivePlayback, !model.showSettings, !model.showAddQueue,
              !showFeedInfo, !showYouTubeHome else {
            preview.stop(owner: previewOwner)
            previewCandidate = nil
            return
        }
        let visibleIDs = Set(videos.map(\.id))
        previewCandidate = FeedPreviewSelection.candidate(frames: previewFrames.filter { visibleIDs.contains($0.key) },
                                                          viewport: previewViewport, current: previewCandidate)
        preview.select(previewCandidate, owner: previewOwner, api: model.api, revision: settings.revision)
    }

    private var heading: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    FeedChip(title: "For you", selected: selectedFeed == .forYou) { selectFeed(.forYou) }
                    FeedChip(title: "Subscriptions", selected: selectedFeed == .subscriptions) {
                        selectFeed(.subscriptions)
                    }
                    FeedChip(title: "Popular", selected: selectedFeed == .popular) { selectFeed(.popular) }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .fixedSize(horizontal: false, vertical: true)
            Button { showFeedInfo = true } label: {
                Image(systemName: "info.circle").foregroundStyle(Theme.muted).frame(width: 44, height: 44)
            }.accessibilityLabel("About this feed")
        }.padding(.horizontal, 12)
    }

    @MainActor private func selectFeed(_ selection: FeedSelection) {
        searchFocused = false
        if selection == selectedFeed && cleanQuery.isEmpty {
            Task { await load() }
            return
        }
        // Invalidate old first-page/pagination tasks before changing identity,
        // including a quick A → B → A selection while A is still loading.
        loadGeneration = UUID()
        preview.stop(owner: previewOwner)
        previewCandidate = nil
        previewFrames.removeAll()
        videos = []
        nextPageToken = nil
        resolvedSource = nil
        fallbackReason = nil
        recommendationPage = nil
        seenPageTokens.removeAll()
        error = nil
        paginationError = nil
        needsRecommendationRefresh = false
        loadedIdentity = nil
        hasLoaded = false
        isLoadingMore = false
        selectedFeed = selection
        query = ""
        isLoading = settings.hasToken && (!isSubscriptions || account.isSignedIn)
    }

    private var recommendationsEmptyState: some View {
        VStack(spacing: 6) {
            if recommendationPage?.partial == true {
                EmptyState(icon: "arrow.clockwise", title: "No recommendations yet",
                           message: "Some sources couldn’t load.", action: "Retry") { Task { await load() } }
            } else if recommendationPage?.emptyReason == "no_unwatched_results" {
                EmptyState(icon: "checkmark.circle", title: "You’re all caught up",
                           message: "Watch something new to discover more.", action: "Search") { searchFocused = true }
            } else {
                EmptyState(icon: "play.rectangle", title: "Start watching",
                           message: "Your For you feed builds as you watch.", action: "Search") { searchFocused = true }
            }
            if !account.isSignedIn {
                Button("Sign in for your subscriptions") { model.showSettings = true }
                    .font(.subheadline.weight(.semibold)).padding(.bottom, 24)
            }
        }
    }

    private var feedInfo: some View {
        NavigationStack {
            Form {
                Section("Current feed") {
                    Text(cleanQuery.isEmpty ? sourceDescription : "YouTube search")
                    if let fallbackReason { Text(fallbackReason).font(.subheadline).foregroundStyle(Theme.muted) }
                    if let notice = recommendationPage?.notice { Text(notice).font(.subheadline).foregroundStyle(Theme.muted) }
                    if let error { Text(error).font(.subheadline).foregroundStyle(Theme.muted) }
                }
                if isSubscriptions {
                    Section {
                        Toggle("Use official subscriptions", isOn: $prefersOfficialSubscriptions)
                        Text("The official feed gathers recent public uploads from your channels. When available, the experimental YouTube TV feed preserves YouTube’s own ordering. If TV is unavailable, HikaTube tries the official feed.")
                            .font(.footnote).foregroundStyle(Theme.muted)
                    }
                } else {
                    Section {
                        Text("Recommended by HikaTube from your viewing and subscriptions. This is not YouTube’s personal Home feed.")
                            .font(.footnote).foregroundStyle(Theme.muted)
                        Text("Viewing activity comes from recent playback in your Mac’s HikaTube library, shared by devices using that library. Signing in adds your current YouTube subscriptions. YouTube watch history is not used. Popular remains a separate public chart.")
                            .font(.footnote).foregroundStyle(Theme.muted)
                        if !account.isSignedIn {
                            Button("Sign in to YouTube") { openSettingsAfterFeedInfo = true; showFeedInfo = false }
                        }
                        Button("Refresh For you") {
                            showFeedInfo = false
                            selectFeed(.forYou)
                        }
                        Button("Open YouTube Home") { openYouTubeAfterFeedInfo = true; showFeedInfo = false }
                    }
                }
            }
            .navigationTitle("About this feed").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showFeedInfo = false } } }
        }.presentationDetents([.medium, .large])
    }

    @MainActor private func load() async {
        let generation = UUID()
        loadGeneration = generation
        let requestedIdentity = identity
        isLoadingMore = false
        if loadedIdentity != requestedIdentity {
            videos = []
            nextPageToken = nil
            resolvedSource = nil
            fallbackReason = nil
            recommendationPage = nil
            seenPageTokens.removeAll()
            hasLoaded = false
            loadedIdentity = requestedIdentity
        }
        error = nil
        paginationError = nil
        needsRecommendationRefresh = false
        guard settings.hasToken, !isSubscriptions || account.isSignedIn || !cleanQuery.isEmpty else { isLoading = false; return }
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            let result: ItemList<Video>
            let actualSource: BrowseFeedSource?
            let reason: String?
            let recommendations: RecommendationPage?
            if !cleanQuery.isEmpty {
                result = try await model.api.search(cleanQuery)
                actualSource = nil
                reason = nil
                recommendations = nil
            } else {
                let loaded = try await FeedLoader.load(api: model.api, source: requestedSource)
                result = loaded.page
                actualSource = loaded.source
                reason = loaded.fallbackReason
                recommendations = loaded.recommendations
            }
            guard !Task.isCancelled, requestedIdentity == identity, generation == loadGeneration else { return }
            var seen = Set<String>()
            videos = result.items.filter { seen.insert($0.id).inserted }
            nextPageToken = result.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
            seenPageTokens.removeAll()
            resolvedSource = actualSource
            fallbackReason = reason
            recommendationPage = recommendations
            hasLoaded = true
        } catch is CancellationError { }
        catch {
            if !Task.isCancelled && requestedIdentity == identity && generation == loadGeneration {
                self.error = error.localizedDescription
            }
        }
    }

    @MainActor private func loadMore() async {
        guard loadedIdentity == identity, hasLoaded,
              let token = nextPageToken, !isLoading, !isLoadingMore else { return }
        let requestedIdentity = identity
        let generation = loadGeneration
        isLoadingMore = true
        defer { if generation == loadGeneration { isLoadingMore = false } }
        do {
            let result: ItemList<Video>
            if !cleanQuery.isEmpty { result = try await model.api.search(cleanQuery, pageToken: token) }
            else { result = try await FeedLoader.load(api: model.api, source: displayedSource, pageToken: token).page }
            guard !Task.isCancelled, requestedIdentity == identity, generation == loadGeneration else { return }
            var seen = Set(videos.map(\.id))
            videos.append(contentsOf: result.items.filter { seen.insert($0.id).inserted })
            // Official pages enumerate channels; keep their combined uploads
            // chronological. TV and search retain the provider’s ranking.
            if cleanQuery.isEmpty && displayedSource == .subscriptions {
                videos.sort {
                    let left = $0.publishedAt ?? ""
                    let right = $1.publishedAt ?? ""
                    return left == right ? $0.id < $1.id : left > right
                }
            }
            seenPageTokens.insert(token)
            nextPageToken = result.nextPageToken.flatMap { $0.isEmpty || seenPageTokens.contains($0) ? nil : $0 }
            paginationError = nil
            needsRecommendationRefresh = false
        } catch is CancellationError { }
        catch {
            if !Task.isCancelled && requestedIdentity == identity && generation == loadGeneration {
                needsRecommendationRefresh = displayedSource == .recommendations && (error as? APIError)?.statusCode == 410
                paginationError = needsRecommendationRefresh ? "Recommendations expired. Refresh to continue." : error.localizedDescription
            }
        }
    }
}

private struct YouTubeHomeBrowser: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: URL(string: "https://m.youtube.com/")!)
        controller.dismissButtonStyle = .done
        return controller
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) { }
}
