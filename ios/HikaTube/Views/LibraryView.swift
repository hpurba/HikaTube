import SwiftUI
import HikaTubeCore

struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var account: GoogleAccount
    @State private var playlists: [Playlist] = []
    @State private var isLoading = false
    @State private var error: String?
    @State private var libraryGeneration = UUID()
    @State private var libraryIdentity: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    accountHeader
                        .padding(.horizontal, 16)
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Library").font(.title2.bold())
                        HStack(spacing: 8) {
                            Text("Playlists").font(.subheadline.weight(.semibold))
                                .foregroundStyle(.black).padding(.horizontal, 14).padding(.vertical, 10)
                                .background(.white, in: RoundedRectangle(cornerRadius: 8))
                                .accessibilityAddTraits(.isSelected)
                            NavigationLink { OfflineLibraryView() } label: {
                                Label("Downloads", systemImage: "arrow.down.to.line")
                                    .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 14).padding(.vertical, 10)
                                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal, 16)
                    if !account.isSignedIn {
                        EmptyState(icon: "person.crop.circle", title: "Your YouTube library",
                                   message: "Sign in to see your playlists.",
                                   action: "Sign in") { model.showSettings = true }
                    } else {
                        if isLoading && playlists.isEmpty {
                            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 30)
                                .accessibilityLabel("Loading playlists")
                        }
                        if let error {
                            VStack(alignment: .leading, spacing: 8) {
                                InlineError(message: error)
                                Button("Retry") { Task { await load() } }.disabled(isLoading)
                            }.padding(.horizontal, 16)
                        }
                        if playlists.isEmpty && !isLoading && error == nil {
                            EmptyState(icon: "rectangle.stack", title: "No playlists yet",
                                       message: "Playlists you create in YouTube appear here.")
                        }
                        LazyVStack(spacing: 20) {
                            ForEach(playlists) { playlist in
                                HStack(spacing: 4) {
                                    NavigationLink { PlaylistVideosView(playlist: playlist) } label: {
                                        HStack(spacing: 12) {
                                            PlaylistArtwork(playlist: playlist).frame(width: 138)
                                            VStack(alignment: .leading, spacing: 5) {
                                                Text(playlist.title).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(2)
                                                Text(playlist.itemCount.map { "Playlist · \($0) \($0 == 1 ? "video" : "videos")" } ?? "Playlist")
                                                    .font(.caption).foregroundStyle(Theme.muted)
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        }.contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    OverflowMenu(title: playlist.title, revision: playlist) {
                                        if let url = playlistURL(playlist) {
                                            ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                                            Link(destination: url) { Label("Open in YouTube", systemImage: "arrow.up.right.square") }
                                        }
                                    }
                                    .accessibilityIdentifier("playlist-actions-\(playlist.id)")
                                }
                            }
                        }
                        .padding(.leading, 16).padding(.trailing, 4)
                    }
                }.padding(.top, 16).padding(.bottom, 24)
                    .frame(maxWidth: 700).frame(maxWidth: .infinity)
            }
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .modifier(ChannelNavigationDestination(tab: 3))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { model.showSettings = true } label: {
                        HStack(spacing: 6) {
                            Text("Accounts")
                            Image(systemName: "chevron.down").font(.caption2)
                        }
                        .font(.subheadline.weight(.medium)).foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .overlay(Capsule().stroke(Theme.muted.opacity(0.35), lineWidth: 1))
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { model.showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
            .refreshable { await load() }
            .task(id: "\(account.revision)|\(settings.revision)") { await load() }
        }
    }

    private var accountHeader: some View {
        HStack(spacing: 16) {
            AsyncImage(url: account.photoURL) { phase in
                if let image = phase.image { image.resizable().scaledToFill() }
                else {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable().scaledToFit().foregroundStyle(Theme.muted)
                }
            }
            .frame(width: 72, height: 72).clipShape(Circle()).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 7) {
                Text(account.name ?? "You").font(.title2.bold()).lineLimit(2)
                Button {
                    model.showSettings = true
                } label: {
                    HStack(spacing: 4) {
                        Text(account.isSignedIn ? "Manage account" : "Sign in")
                        Image(systemName: "chevron.right").font(.caption2)
                    }
                    .font(.caption).foregroundStyle(Theme.muted).frame(minHeight: 44)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @MainActor private func load() async {
        let generation = UUID()
        libraryGeneration = generation
        let accountRevision = account.revision
        let settingsRevision = settings.revision
        let identity = "\(accountRevision)|\(settingsRevision)"
        if libraryIdentity != identity {
            playlists = []
            error = nil
            libraryIdentity = identity
        }
        guard account.isSignedIn else { playlists = []; error = nil; isLoading = false; return }
        isLoading = true
        defer { if libraryGeneration == generation { isLoading = false } }
        do {
            let result = try await model.api.playlists()
            guard !Task.isCancelled, libraryGeneration == generation,
                  account.revision == accountRevision, settings.revision == settingsRevision else { return }
            playlists = result
            error = nil
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, libraryGeneration == generation,
                  account.revision == accountRevision, settings.revision == settingsRevision else { return }
            self.error = error.localizedDescription
        }
    }
}

struct PlaylistVideosView: View {
    let playlist: Playlist
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var account: GoogleAccount
    @State private var pages = PaginatedItems<Video>()
    @State private var error: String?
    @State private var paginationError: String?
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var loadedIdentity: String?
    @State private var hasLoadedFirstPage = false
    @State private var generation = UUID()
    @State private var manualRequest: Task<Void, Never>?

    private var identity: String { "\(playlist.id)|\(settings.revision)|\(account.revision)" }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                playlistHeader
                if isLoading && pages.items.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding(30).accessibilityLabel("Loading videos")
                }
                if let error {
                    VStack(alignment: .leading, spacing: 8) {
                        InlineError(message: error)
                        Button("Retry") { reload() }.disabled(isLoading)
                    }.padding(.horizontal, 16)
                }
                if !isLoading && pages.items.isEmpty && error == nil {
                    EmptyState(icon: "rectangle.stack", title: pages.nextPageToken == nil ? "No available videos" : "More videos are available",
                               message: pages.nextPageToken == nil ? "This playlist is empty or its videos aren’t available to this account." : "Continue to the next page.")
                }
                ForEach(Array(pages.items.enumerated()), id: \.element.id) { index, video in
                    CompactVideoRowLink(video: video)
                        .padding(.leading, 16).padding(.trailing, 4)
                        .onAppear {
                            guard FeedPagination.shouldPrefetch(visibleIndex: index, itemCount: pages.items.count),
                                  pages.nextPageToken != nil, paginationError == nil else { return }
                            requestMore()
                        }
                }
                if let paginationError {
                    InlineError(message: paginationError).padding(.horizontal, 16)
                }
                if pages.repeatedTokenDetected {
                    Text("More videos couldn’t be loaded. Pull down to refresh.")
                        .font(.caption).foregroundStyle(Theme.muted).padding(.horizontal, 16)
                }
                if pages.nextPageToken != nil {
                    Button { requestMore() } label: {
                        HStack {
                            Spacer()
                            if isLoadingMore { ProgressView() }
                            else { Text(paginationError == nil ? "Show more" : "Retry") }
                            Spacer()
                        }.font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                    }.disabled(isLoading || isLoadingMore)
                }
            }.padding(.bottom, 24).frame(maxWidth: 700).frame(maxWidth: .infinity)
        }
        .background(Theme.background).navigationTitle(playlist.title).navigationBarTitleDisplayMode(.inline)
        .refreshable { manualRequest?.cancel(); await load() }
        .task(id: identity) {
            manualRequest?.cancel()
            if loadedIdentity != identity || !hasLoadedFirstPage { await load() }
        }
        .onDisappear {
            manualRequest?.cancel()
            generation = UUID()
            isLoading = false
            isLoadingMore = false
        }
    }

    private var playlistHeader: some View {
        VStack(alignment: .leading, spacing: 16) {
            Thumbnail(url: playlist.thumbnailUrl ?? pages.items.first?.thumbnailUrl, cornerRadius: 12)
            VStack(alignment: .leading, spacing: 8) {
                Text(playlist.title).font(.title2.bold())
                Text(playlist.itemCount.map { "Playlist · \($0) \($0 == 1 ? "video" : "videos")" } ?? "Playlist")
                    .font(.caption).foregroundStyle(Theme.muted)
                if let description = playlist.description, !description.isEmpty {
                    DisclosureGroup("Description") {
                        Text(description).font(.subheadline).foregroundStyle(Theme.muted)
                            .textSelection(.enabled).padding(.top, 8)
                    }.font(.caption)
                }
            }
            if let url = playlistURL(playlist) {
                HStack(spacing: 12) {
                    Link(destination: url) {
                        Label("Open in YouTube", systemImage: "arrow.up.right.square")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(minHeight: 44)
                            .background(Theme.surface, in: Capsule())
                    }
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up").foregroundStyle(.white)
                            .frame(width: 44, height: 44).background(Theme.surface, in: Circle())
                    }.accessibilityLabel("Share playlist")
                }
            }
        }
        .padding(16)
        .background(LinearGradient(colors: [Theme.surface, Theme.background], startPoint: .top, endPoint: .bottom))
    }

    @MainActor private func reload() {
        manualRequest?.cancel()
        manualRequest = Task { await load() }
    }

    @MainActor private func requestMore() {
        guard !isLoading && !isLoadingMore else { return }
        manualRequest?.cancel()
        manualRequest = Task { await loadMore() }
    }

    @MainActor private func load() async {
        let requestedIdentity = identity
        let requestGeneration = UUID()
        generation = requestGeneration
        if loadedIdentity != requestedIdentity {
            pages = PaginatedItems()
            loadedIdentity = requestedIdentity
            hasLoadedFirstPage = false
        }
        isLoading = true
        isLoadingMore = false
        error = nil
        paginationError = nil
        defer { if generation == requestGeneration { isLoading = false } }
        do {
            let page = try await model.api.playlistItems(playlist.id)
            guard !Task.isCancelled, generation == requestGeneration, requestedIdentity == identity else { return }
            var replacement = PaginatedItems<Video>()
            replacement.append(page.items, nextPageToken: page.nextPageToken)
            pages = replacement
            hasLoadedFirstPage = true
        }
        catch is CancellationError { }
        catch {
            guard !Task.isCancelled, generation == requestGeneration, requestedIdentity == identity else { return }
            self.error = error.localizedDescription
        }
    }

    @MainActor private func loadMore() async {
        guard let token = pages.nextPageToken, !isLoading, !isLoadingMore else { return }
        let requestedIdentity = identity
        let requestGeneration = generation
        isLoadingMore = true
        defer { if generation == requestGeneration { isLoadingMore = false } }
        do {
            let page = try await model.api.playlistItems(playlist.id, pageToken: token)
            guard !Task.isCancelled, generation == requestGeneration, requestedIdentity == identity,
                  pages.nextPageToken == token else { return }
            pages.append(page.items, nextPageToken: page.nextPageToken, requestedToken: token)
            paginationError = nil
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, generation == requestGeneration, requestedIdentity == identity else { return }
            paginationError = error.localizedDescription
        }
    }
}

struct PlaylistArtwork: View {
    let playlist: Playlist
    var body: some View {
        Thumbnail(url: playlist.thumbnailUrl, cornerRadius: 8)
            .overlay(alignment: .bottomTrailing) {
                Label(playlist.itemCount.map(String.init) ?? "Playlist", systemImage: "list.bullet")
                    .font(.caption2.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 5))
                    .padding(6)
            }
            .background(alignment: .top) {
                RoundedRectangle(cornerRadius: 8).fill(Theme.muted.opacity(0.25))
                    .padding(.horizontal, 8).offset(y: -5)
            }
            .padding(.top, 5)
            .accessibilityHidden(true)
    }
}

private func playlistURL(_ playlist: Playlist) -> URL? {
    var components = URLComponents(string: "https://www.youtube.com/playlist")
    components?.queryItems = [URLQueryItem(name: "list", value: playlist.id)]
    return components?.url
}
