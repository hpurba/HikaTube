import SwiftUI
import HikaTubeCore

struct VideoDetailView: View {
    let video: Video
    private let automaticallyPrepare: Bool
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: GoogleAccount
    @State private var loadedVideo: Video?
    @StateObject private var comments = CommentsCoordinator()
    @State private var showSave = false
    @State private var openSettingsAfterSave = false
    @State private var showDescription = false
    @State private var isStartingDownload = false
    @State private var downloadError: String?
    @State private var hasPreparedOnOpen = false

    init(video: Video, automaticallyPrepare: Bool = true, initialDownloadError: String? = nil) {
        self.video = video
        self.automaticallyPrepare = automaticallyPrepare
        _downloadError = State(initialValue: initialDownloadError)
    }

    private var current: Video { loadedVideo ?? video }
    private var queued: QueueItem? { model.queue.first { $0.videoId == video.id } }
    private var canDownloadYouTube: Bool {
        model.isConnected && model.configuration?.capabilities.youtubeDownloads == true
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 21) {
                ZStack {
                    Thumbnail(url: current.thumbnailUrl, duration: current.durationSeconds)
                    Button { Task { await downloadOrWatch() } } label: {
                        if isStartingDownload {
                            ProgressView().frame(width: 66, height: 66)
                                .background(.black.opacity(0.65), in: Circle())
                        } else {
                            Image(systemName: "play.fill")
                                .font(.title).foregroundStyle(.white)
                                .frame(width: 66, height: 66)
                                .background(.black.opacity(0.65), in: Circle())
                        }
                    }.disabled(isStartingDownload || (queued == nil && !canDownloadYouTube))
                        .accessibilityLabel(queued?.status == .ready ? "Watch in HikaTube" : queued != nil ? "View download progress" : "Download on Mac mini")
                }
                Text(current.title).font(.title2.weight(.bold))
                Text([DisplayFormat.views(current.viewCount), current.publishedAt.map { String($0.prefix(10)) }].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(Theme.muted)
                HStack {
                    ChannelIdentityLink(channelID: current.navigableChannelID, title: current.channel,
                                        thumbnailURL: current.channelThumbnailUrl, avatarSize: 40)
                    Spacer()
                    Button {
                        if account.isSignedIn { showSave = true } else { model.showSettings = true }
                    } label: { Label("Save", systemImage: "text.badge.plus") }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Theme.surface, in: Capsule())
                }
                downloadActions
                if let downloadError { InlineError(message: downloadError) }
                if let url = current.watchURL {
                    Link(destination: url) { Label("Open in YouTube", systemImage: "arrow.up.right.square").frame(maxWidth: .infinity) }
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.muted).padding(.vertical, 5)
                }
                if let description = current.description, !description.isEmpty {
                    DisclosureGroup("About this video", isExpanded: $showDescription) {
                        Text(description).font(.subheadline).foregroundStyle(Theme.muted).lineSpacing(4)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 12)
                    }.font(.headline).padding(16).background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
                }
                Divider()
                Text("Comments").font(.title3.bold())
                CommentsSection(comments: comments, videoID: video.id)
            }.padding(18).padding(.bottom, 25)
        }
        .background(Theme.background)
        .navigationTitle("Video").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showSave, onDismiss: {
            guard openSettingsAfterSave else { return }
            openSettingsAfterSave = false
            model.showSettings = true
        }) { SaveToPlaylistView(video: current, openSettings: { openSettingsAfterSave = true }) }
        .task {
            async let detail: Void = loadDetail()
            if automaticallyPrepare && !hasPreparedOnOpen {
                hasPreparedOnOpen = true
                if let queued { model.requestOverview(for: queued.id) }
                else if canDownloadYouTube { await downloadOrWatch() }
            }
            _ = await detail
        }
    }

    @ViewBuilder private var downloadActions: some View {
        if let queued {
            Button { model.playbackPresentation.open(item: queued, model: model) } label: {
                HStack {
                    Label(queued.status == .ready ? "Watch in HikaTube" : "View download progress",
                          systemImage: queued.status == .ready ? "play.rectangle" : "arrow.down.circle")
                    Spacer()
                    StatusPill(status: queued.status)
                }.font(.subheadline).padding(15).background(Theme.surface, in: RoundedRectangle(cornerRadius: 13))
            }.buttonStyle(.plain)
        } else {
            Button { Task { await downloadOrWatch() } } label: {
                HStack {
                    if isStartingDownload { ProgressView() }
                    else { Label("Download on Mac mini", systemImage: "arrow.down.circle") }
                }.frame(maxWidth: .infinity)
            }.buttonStyle(PrimaryButtonStyle()).disabled(!canDownloadYouTube || isStartingDownload)
                .opacity(canDownloadYouTube ? 1 : 0.4)
            if !canDownloadYouTube {
                Text(model.isConnected ? "YouTube downloads aren’t enabled on this backend. Open this video in YouTube, or download a supported direct video link to watch in HikaTube." : "Connect your Mac mini in Settings to check server download availability.")
                    .font(.caption).foregroundStyle(Theme.muted).lineSpacing(3)
                Button("Download a supported video link") { model.beginDownload() }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.accent)
            }
        }
    }

    @MainActor private func downloadOrWatch() async {
        guard !isStartingDownload else { return }
        if let queued {
            model.requestOverview(for: queued.id)
            model.playbackPresentation.open(item: queued, model: model)
            return
        }
        guard canDownloadYouTube, let url = current.watchURL else { return }
        isStartingDownload = true
        defer { isStartingDownload = false }
        do {
            let item = try await model.startDownload(url.absoluteString)
            model.requestOverview(for: item.id)
            downloadError = nil
            model.playbackPresentation.open(item: item, model: model)
        } catch {
            if !Task.isCancelled { downloadError = error.localizedDescription }
        }
    }

    @MainActor private func loadDetail() async {
        do { loadedVideo = try await model.api.video(video.id) }
        catch { /* Keep the usable metadata supplied by the feed. Comments report their own errors. */ }
    }

}

struct SaveToPlaylistView: View {
    let video: Video
    let openSettings: () -> Void
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: GoogleAccount
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var playlists: [Playlist] = []
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var isLoading = false
    @State private var hasLoaded = false
    @State private var savingID: String?
    @State private var selectedPlaylistID: String?
    @State private var savedTitle: String?
    @State private var loadGeneration = UUID()
    @State private var loadedIdentity: String?

    private var identity: String { "\(settings.revision)|\(account.revision)" }
    private var selectedPlaylist: Playlist? { playlists.first { $0.id == selectedPlaylistID } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    CompactVideoRow(video: video, thumbnailWidth: 96)
                        .padding(.vertical, 6)
                }
                .listRowBackground(Theme.background)
                .listRowSeparator(.hidden)
                if let savedTitle {
                    Section {
                        Label("Saved to \(savedTitle)", systemImage: "checkmark.circle.fill")
                            .font(.headline).foregroundStyle(Theme.mint).padding(.vertical, 16)
                    }.listRowBackground(Theme.background)
                } else if !account.isSignedIn {
                    Section {
                        Text("Sign in to save videos to your YouTube playlists.")
                            .font(.subheadline).foregroundStyle(Theme.muted)
                        Button("Sign in") { openSettings(); dismiss() }
                    }.listRowBackground(Theme.background)
                } else {
                    Section {
                        if isLoading {
                            ProgressView().frame(maxWidth: .infinity).padding(16)
                                .accessibilityLabel("Loading playlists")
                        }
                        if let loadError {
                            InlineError(message: loadError)
                            Button("Retry") { Task { await load() } }.disabled(isLoading)
                        }
                        ForEach(playlists) { playlist in
                            Button {
                                selectedPlaylistID = playlist.id
                                saveError = nil
                            } label: {
                                HStack(spacing: 12) {
                                    PlaylistArtwork(playlist: playlist).frame(width: 72)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(playlist.title).font(.subheadline.weight(.medium)).foregroundStyle(.white).lineLimit(2)
                                        if let count = playlist.itemCount {
                                            Text("\(count) \(count == 1 ? "video" : "videos")").font(.caption).foregroundStyle(Theme.muted)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    Image(systemName: selectedPlaylistID == playlist.id ? "checkmark.circle.fill" : "circle")
                                        .font(.title3).foregroundStyle(selectedPlaylistID == playlist.id ? .white : Theme.muted)
                                }.padding(.vertical, 6).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(savingID != nil)
                            .accessibilityAddTraits(selectedPlaylistID == playlist.id ? .isSelected : [])
                        }
                        if playlists.isEmpty && !isLoading && hasLoaded && loadError == nil {
                            Text("Create a playlist in YouTube, then pull down to refresh.")
                                .font(.subheadline).foregroundStyle(Theme.muted).padding(.vertical, 16)
                        }
                    } header: { Text("Choose a playlist").textCase(nil) }
                    .listRowBackground(Theme.background)
                    .listRowSeparator(.hidden)
                }
                if let saveError {
                    Section { InlineError(message: saveError) }.listRowBackground(Theme.background)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden).background(Theme.background)
            .navigationTitle("Save to playlist").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(savingID != nil) } }
            .safeAreaInset(edge: .bottom) {
                if savedTitle == nil && account.isSignedIn {
                    Button {
                        if let selectedPlaylist { Task { await save(selectedPlaylist) } }
                    } label: {
                        HStack {
                            if savingID != nil { ProgressView().tint(.black) }
                            Text(savingID != nil ? "Saving…" : saveError != nil ? "Retry save" : "Save")
                        }.frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(selectedPlaylist == nil || savingID != nil)
                    .opacity(selectedPlaylist == nil ? 0.4 : 1)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(Theme.background)
                }
            }
            .refreshable { guard savingID == nil else { return }; await load() }
            .task(id: identity) { await load() }
        }
        .interactiveDismissDisabled(savingID != nil)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    @MainActor private func load() async {
        let requestIdentity = identity
        let generation = UUID()
        loadGeneration = generation
        if loadedIdentity != requestIdentity {
            playlists = []
            selectedPlaylistID = nil
            savedTitle = nil
            saveError = nil
            hasLoaded = false
            loadedIdentity = requestIdentity
        }
        loadError = nil
        guard account.isSignedIn else { isLoading = false; return }
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            let result = try await model.api.playlists()
            guard !Task.isCancelled, generation == loadGeneration, requestIdentity == identity else { return }
            playlists = result
            if !result.contains(where: { $0.id == selectedPlaylistID }) { selectedPlaylistID = nil }
            hasLoaded = true
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, generation == loadGeneration, requestIdentity == identity else { return }
            loadError = error.localizedDescription
        }
    }

    @MainActor private func save(_ playlist: Playlist) async {
        guard savingID == nil else { return }
        let requestIdentity = identity
        savingID = playlist.id
        saveError = nil
        defer { savingID = nil }
        do {
            // Selecting a row never requests write permission. Consent is only
            // requested by APIClient after this explicit Save action.
            try await model.api.save(video: video.id, playlist: playlist.id)
            guard !Task.isCancelled, requestIdentity == identity else { return }
            savedTitle = playlist.title
        } catch {
            guard !Task.isCancelled, requestIdentity == identity else { return }
            saveError = error.localizedDescription
        }
    }
}
