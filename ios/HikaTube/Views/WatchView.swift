import SwiftUI
import UIKit
import HikaTubeCore

private struct PlaybackSpeedMenuRevision: Equatable {
    let session: ObjectIdentifier
    let speed: Double
    let isReady: Bool
    let canFastForward: Bool
}

private struct WatchMenuRevision: Equatable {
    let watch: ObjectIdentifier
    let itemID: String?
    let videoID: String?
    let youtubeURL: URL?
    let origin: String?
    let settingsRevision: UUID
    let canContactOriginal: Bool
    let isDeleting: Bool
}

/// A single watch page: preparation, inline playback, metadata and comments.
struct WatchView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: GoogleAccount
    @Environment(\.dismiss) private var dismiss
    @StateObject private var watch: WatchCoordinator
    private var presentation: PlaybackPresentation? = nil
    private var minimized = false
    private var landscapeOverride: Bool? = nil
    private var fullscreen: PlayerFullscreenState { watch.fullscreen }
    @State private var nativeFullscreen = false
    @State private var showSpoilers = false
    @State private var showDescription = false
    @State private var showPlaybackInfo = false
    @State private var showComments = false
    @State private var openSettingsAfterComments = false
    @State private var showOverviewTools = false
    @State private var videoToSave: Video?
    @State private var openSettingsAfterSave = false
    @State private var pendingDeletion: QueueItem?
    @State private var isDeleting = false
    @State private var deletionError: String?
    @State private var pendingLocalRemoval: OfflineVideo?

    init(video: Video) { _watch = StateObject(wrappedValue: WatchCoordinator(video: video)) }
    init(item: QueueItem) { _watch = StateObject(wrappedValue: WatchCoordinator(item: item)) }
    init(offline: OfflineVideo) { _watch = StateObject(wrappedValue: WatchCoordinator(offline: offline)) }

    init(watch: WatchCoordinator, presentation: PlaybackPresentation, minimized: Bool, landscapeOverride: Bool? = nil) {
        _watch = StateObject(wrappedValue: watch)
        self.presentation = presentation
        self.minimized = minimized
        self.landscapeOverride = landscapeOverride
    }

    private var localEntry: OfflineVideo? {
        guard let origin = watch.origin, let item = watch.item else { return nil }
        return model.offline.entry(origin: origin, queueID: item.id)
    }
    private var localTransfer: OfflineTransfer? {
        guard let origin = watch.origin, let item = watch.item else { return nil }
        return model.offline.transfer(origin: origin, queueID: item.id)
    }
    private var currentSummary: String? {
        (watch.canContactOriginal(model) ? watch.item.flatMap { model.overview(for: $0.id)?.summary } : nil) ?? localEntry?.overview ?? watch.savedOverview
    }

    var body: some View {
        WatchPlayerLayout(manualFullscreen: Binding(get: { fullscreen.manualFullscreen }, set: { fullscreen.manualFullscreen = $0 }),
                          suppressLandscapeFullscreen: Binding(get: { fullscreen.suppressLandscapeFullscreen }, set: { fullscreen.suppressLandscapeFullscreen = $0 }),
                          minimized: minimized,
                          landscapeOverride: landscapeOverride,
                          onLayoutChange: { fullscreen.updateLayout(landscape: $0, minimized: $1) }) { expanded, landscape, safeArea in
            HStack(spacing: 0) {
                playerRegion(expanded: expanded, landscape: landscape, safeArea: safeArea)
                    .frame(width: minimized ? 112 : nil)
                if minimized { miniControls }
            }
        } details: {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 18) {
                        metadata
                        playbackActions
                        if let localTransfer { OfflineTransferStatus(transfer: localTransfer) }
                        if let warning = model.offline.storageError { InlineError(message: warning) }
                        overviewPanel
                        if let error = watch.queueError { InlineError(message: error) }
                        if let deletionError { InlineError(message: deletionError) }
                        if let warning = model.playbackReports.warning { InlineError(message: warning) }
                        if let description = watch.video?.description, !description.isEmpty {
                            DisclosureGroup("Description", isExpanded: $showDescription) {
                                Text(description).font(.subheadline).foregroundStyle(Theme.muted)
                                    .lineSpacing(4).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 10)
                            }.font(.subheadline.weight(.semibold))
                        }
                        commentsPreview
                        nextControls
                    }.padding(.horizontal, 16)
                    if watch.youtubeID != nil { suggestedVideos }
                }.padding(.top, 16).padding(.bottom, 24)
            }.background(Theme.background)
        }
        .background(Theme.background)
        .task { if presentation == nil { await watch.run(model: model) } }
        .onDisappear {
            // AVKit temporarily covers the watch page when its own fullscreen
            // button is used. That transition must keep the same session alive.
            if presentation == nil && !nativeFullscreen { watch.stop() }
        }
        .onChange(of: watch.item?.id) { _, _ in
            showSpoilers = false
            showDescription = false
            deletionError = nil
        }
        .sheet(isPresented: $showPlaybackInfo) { playbackInfo }
        .sheet(isPresented: $showComments, onDismiss: {
            guard openSettingsAfterComments else { return }
            openSettingsAfterComments = false
            model.showSettings = true
        }) {
            NavigationStack {
                ScrollView {
                    CommentsSection(comments: watch.comments, videoID: watch.youtubeID, openSettings: {
                        openSettingsAfterComments = true
                        showComments = false
                    }).padding(20)
                }
                    .background(Theme.background)
                    .navigationTitle("Comments")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showComments = false } } }
            }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showOverviewTools) {
            if let item = watch.item { OverviewView(queueId: item.id, title: watch.title) }
        }
        .sheet(item: $videoToSave, onDismiss: {
            guard openSettingsAfterSave else { return }
            openSettingsAfterSave = false
            model.showSettings = true
        }) { video in SaveToPlaylistView(video: video, openSettings: { openSettingsAfterSave = true }) }
        .confirmationDialog("Remove this iPhone copy?", isPresented: Binding(
            get: { pendingLocalRemoval != nil }, set: { if !$0 { pendingLocalRemoval = nil } }
        ), titleVisibility: .visible, presenting: pendingLocalRemoval) { entry in
            Button("Remove from iPhone", role: .destructive) {
                let current = watch.item?.id == entry.queueID && watch.origin == entry.origin && watch.isPlayingOffline
                do {
                    try model.offline.remove(entry)
                    if current { closeWatch() }
                } catch {
                    deletionError = error.localizedDescription
                    // A failed filesystem operation must not strand a still-
                    // available copy with a stopped, non-retryable coordinator.
                    if current, model.offline.entry(id: entry.id) == nil { closeWatch() }
                }
            }
        } message: { entry in Text("\(entry.title) will be removed from this iPhone. The Mac mini copy is kept.") }
        .confirmationDialog("Delete this video from your Mac mini?", isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), titleVisibility: .visible, presenting: pendingDeletion) { item in
            Button("Delete video and private data", role: .destructive) { Task { await remove(item) } }
        } message: { item in
            Text("\(item.title) and its media, transcript, and overview will be removed.")
        }
    }

    private func playerRegion(expanded: Bool, landscape: Bool, safeArea: EdgeInsets) -> some View {
        ZStack {
            if let session = watch.session {
                NativePlayer(session: session, onFullscreenChange: { nativeFullscreen = $0 },
                             onRetry: { watch.retryPlayback(model: model) },
                             allowsPictureInPicture: presentation != nil,
                             showsPlaybackControls: !minimized,
                             onPictureInPictureChange: { presentation?.setPictureInPictureActive($0, for: watch) },
                             onRestoreFromPictureInPicture: {
                                 restoreWatch()
                             }, onMinimize: presentation != nil && !minimized ? {
                                 minimizeOrClose()
                             } : nil,
                             fullscreenState: fullscreen,
                             onFullscreenExit: { exitFullscreen(landscape: landscape) })
                if let error = watch.playbackError {
                    VStack(spacing: 10) {
                        Text(error).font(.caption).multilineTextAlignment(.center)
                        Button("Retry playback") { watch.retryPlayback(model: model) }.font(.subheadline.weight(.semibold))
                    }.padding(15).background(.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 12)).padding(20)
                }
            } else {
                Thumbnail(url: watch.video?.thumbnailUrl ?? watch.item?.thumbnailUrl, cornerRadius: 0)
                    .overlay(.black.opacity(0.68))
                if minimized { ProgressView().tint(.white) }
                else { preparationStatus }
            }
            // Before a player exists, this is the only way out of preparation.
            // Once AVKit is mounted it owns every over-video control; the app's
            // minimize action lives below the inline video instead.
            if !minimized && watch.session == nil {
                VStack {
                    HStack {
                        Button {
                            if expanded { exitFullscreen(landscape: landscape) }
                            else { minimizeOrClose() }
                        } label: {
                            Image(systemName: "chevron.down").font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.white).frame(width: 44, height: 44)
                                .background(.black.opacity(0.5), in: Circle())
                        }.buttonStyle(.plain)
                            .accessibilityLabel(expanded ? "Exit full screen" : "Minimize player")
                            .accessibilityIdentifier("watch-preparation-back")
                        Spacer()
                    }
                    .padding(.leading, expanded ? max(12, safeArea.leading) : 12)
                    .padding(.top, expanded ? max(12, safeArea.top) : 8)
                    Spacer()
                }
            }
        }.clipped()
        .accessibilityAction(.escape) {
            if expanded { exitFullscreen(landscape: landscape) }
            else { minimizeOrClose() }
        }
        .overlay {
            if minimized {
                Button { restoreWatch() } label: { Color.clear.contentShape(Rectangle()) }
                    .buttonStyle(.plain).accessibilityLabel("Expand player")
            }
        }
    }

    private var miniControls: some View {
        HStack(spacing: 4) {
            Button { restoreWatch() } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(watch.title).font(.subheadline.weight(.medium)).lineLimit(1).foregroundStyle(.white)
                    Text(watch.channel).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Expand \(watch.title)")
            Button { watch.session?.togglePlayback() } label: {
                Image(systemName: watch.session?.isPlaying == true ? "pause.fill" : "play.fill")
                    .font(.system(size: 21)).frame(width: 44, height: 52)
            }.disabled(watch.session == nil).accessibilityLabel(watch.session?.isPlaying == true ? "Pause" : "Play")
            Button { closeWatch() } label: {
                Image(systemName: "xmark").font(.system(size: 19)).frame(width: 44, height: 52)
            }.accessibilityLabel("Close player")
        }.padding(.leading, 10).padding(.trailing, 4).background(Theme.surface)
    }

    private func minimizeOrClose() {
        if let presentation {
            guard presentation.watch === watch else { return }
            presentation.minimize()
        } else { closeWatch() }
    }

    private func closeWatch() {
        if let presentation {
            guard presentation.watch === watch else { return }
            presentation.close()
        } else {
            watch.stop()
            dismiss()
        }
    }

    @discardableResult private func restoreWatch() -> Bool {
        guard let presentation, presentation.watch === watch else { return false }
        let size = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.windows.first { $0.isKeyWindow }?.bounds.size
        fullscreen.updateLayout(landscape: landscapeOverride ?? size.map { $0.width > $0.height } ?? false,
                                minimized: false)
        presentation.restore()
        return true
    }

    @ViewBuilder private var preparationStatus: some View {
        VStack(spacing: 12) {
            if watch.isOpening || watch.isLoadingStream {
                ProgressView("Opening video…")
            } else if let item = watch.item, item.isActive {
                ProgressView(value: item.boundedProgress).tint(Theme.accent).frame(maxWidth: 230)
                Text(item.status == .queued ? "Waiting for download…" : "Downloading · \(Int(item.boundedProgress * 100))%")
                    .font(.subheadline.weight(.semibold))
            } else if let item = watch.item, item.status == .failed {
                Text(item.error ?? "This video could not be prepared.").font(.caption).multilineTextAlignment(.center)
                Button("Retry download") { watch.retryDownload(model: model) }.font(.subheadline.weight(.semibold))
            } else if let error = watch.playbackError ?? watch.queueError {
                Text(error).font(.caption).multilineTextAlignment(.center)
                if watch.item?.status == .ready {
                    Button("Retry playback") { watch.retryPlayback(model: model) }.font(.subheadline.weight(.semibold))
                }
            } else if let reason = watch.unsupportedReason {
                Text(reason).font(.caption).multilineTextAlignment(.center)
                if let url = watch.video?.watchURL { Link("Open in YouTube", destination: url).font(.subheadline.weight(.semibold)) }
            } else { ProgressView("Preparing playback…") }
        }.padding(22).foregroundStyle(.white).frame(maxWidth: 360)
    }

    private var metadata: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                Button { minimizeOrClose() } label: {
                    Image(systemName: "chevron.down").font(.system(size: 18, weight: .semibold))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(presentation == nil ? "Back to videos" : "Minimize player")
                    .accessibilityIdentifier("watch-minimize")
                Text(watch.title).font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            }
            let published = PublishedTimeFormat.relative(publishedAt: watch.video?.publishedAt, providerText: watch.video?.publishedTimeText)
            let details = [DisplayFormat.views(watch.video?.viewCount), published].compactMap { $0 }
            if !details.isEmpty { Text(details.joined(separator: " · ")).font(.caption).foregroundStyle(Theme.muted) }
            HStack(spacing: 10) {
                ChannelIdentityLink(channelID: watch.video?.navigableChannelID, title: watch.channel,
                                    thumbnailURL: watch.video?.channelThumbnailUrl, avatarSize: 36)
                Spacer()
                if let item = watch.item, item.status != .ready { StatusPill(status: item.status) }
            }
        }
    }

    private var playbackActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if watch.video != nil, watch.youtubeID != nil {
                        Button {
                            if account.isSignedIn { videoToSave = watch.video } else { model.showSettings = true }
                        } label: { actionLabel("Save", icon: "bookmark") }
                            .accessibilityLabel("Save to playlist")
                    }
                    if let session = watch.session {
                        let speedRevision = PlaybackSpeedMenuRevision(session: ObjectIdentifier(session),
                            speed: session.selectedSpeed, isReady: session.isReady, canFastForward: session.canFastForward)
                        StableActionMenu(revision: speedRevision) {
                            ForEach(PlaybackOptions.speeds, id: \.self) { speed in
                                Button {
                                    guard watch.session === session else { return }
                                    session.speed(speed)
                                } label: {
                                    if abs(speed - session.selectedSpeed) < 0.01 { Label(PlaybackOptions.label(speed), systemImage: "checkmark") }
                                    else { Text(PlaybackOptions.label(speed)) }
                                }.disabled(!session.isReady || (speed > 2 && !session.canFastForward))
                            }
                        } label: { actionLabel(PlaybackOptions.label(session.selectedSpeed), icon: "speedometer") }
                    }
                    Button { fullscreen.suppressLandscapeFullscreen = false; fullscreen.manualFullscreen = true } label: { actionLabel("Full screen", icon: "arrow.up.left.and.arrow.down.right") }
                        .disabled(watch.session == nil).accessibilityIdentifier("watch-enter-fullscreen")
                    if let item = watch.item, item.status == .ready, let origin = watch.origin {
                        if let localEntry {
                            Button { pendingLocalRemoval = localEntry } label: { actionLabel("On iPhone", icon: "checkmark.circle.fill") }
                        } else if localTransfer?.isActive == true {
                            Button { if let localTransfer { model.offline.cancel(localTransfer.id) } } label: { actionLabel("Cancel save", icon: "xmark.circle") }
                        } else {
                            Button { Task { await model.saveToIPhone(item, expectedOrigin: origin, metadata: watch.video) } } label: { actionLabel("Download", icon: "arrow.down.to.line") }
                                .accessibilityLabel("Download to iPhone")
                        }
                    }
                    let moreRevision = WatchMenuRevision(watch: ObjectIdentifier(watch), itemID: watch.item?.id,
                        videoID: watch.youtubeID, youtubeURL: watch.video?.watchURL,
                        origin: watch.origin, settingsRevision: model.settings.revision,
                        canContactOriginal: watch.canContactOriginal(model), isDeleting: isDeleting)
                    StableActionMenu(revision: moreRevision) {
                        Button { showPlaybackInfo = true } label: { Label("Playback info", systemImage: "info.circle") }
                        if watch.item != nil, watch.canContactOriginal(model) {
                            Button {
                                guard watch.item?.id == moreRevision.itemID, watch.canContactOriginal(model) else { return }
                                showOverviewTools = true
                            } label: { Label("Transcript & overview", systemImage: "text.alignleft") }
                        }
                        if let url = watch.video?.watchURL { Link("Open in YouTube", destination: url) }
                        if watch.item != nil {
                            Divider()
                            Button(role: .destructive) {
                                guard let item = watch.item, item.id == moreRevision.itemID,
                                      watch.origin == moreRevision.origin,
                                      model.settings.revision == moreRevision.settingsRevision,
                                      !isDeleting, watch.canContactOriginal(model) else { return }
                                pendingDeletion = item
                            } label: { Label("Delete from Mac", systemImage: "trash") }
                                .disabled(isDeleting || !watch.canContactOriginal(model))
                        }
                    } label: { actionLabel("More", icon: "ellipsis") }
                }
            }
            if let session = watch.session {
                HStack(spacing: 22) {
                    AirPlayPicker().frame(width: 36, height: 36).accessibilityLabel("AirPlay devices")
                    Spacer()
                    Button { session.skip(-15) } label: { Image(systemName: "gobackward.15").font(.title3).frame(width: 44, height: 44) }
                        .accessibilityLabel("Skip back 15 seconds")
                    Button { session.skip(15) } label: { Image(systemName: "goforward.15").font(.title3).frame(width: 44, height: 44) }
                        .accessibilityLabel("Skip forward 15 seconds")
                }.foregroundStyle(.white)
            }
        }
    }

    @ViewBuilder private var overviewPanel: some View {
        if let item = watch.item {
            VStack(alignment: .leading, spacing: 12) {
                Button { withAnimation { showSpoilers.toggle() } } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles").foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("AI overview").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                            Text(overviewStatus(item)).font(.caption).foregroundStyle(Theme.muted)
                        }
                        Spacer()
                        Image(systemName: showSpoilers ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(Theme.muted)
                    }
                }.buttonStyle(.plain)
                if showSpoilers {
                    Text("Includes spoilers").font(.caption).foregroundStyle(.orange)
                    if let summary = currentSummary, !summary.isEmpty {
                        Text(summary).font(.subheadline).lineSpacing(4).textSelection(.enabled)
                        Text("AI generated · may contain mistakes").font(.caption2).foregroundStyle(Theme.muted)
                    } else if !watch.canContactOriginal(model) {
                        Text("Connect to your Mac to load the overview.")
                            .font(.caption).foregroundStyle(Theme.muted)
                    } else if model.isRequestingOverview(for: item.id) || model.overview(for: item.id)?.isProcessing == true {
                        ProgressView(item.isActive ? "Waiting for the download…" : "Preparing overview…").font(.caption)
                    } else if let error = model.overviewError(for: item.id) ?? model.overview(for: item.id)?.error {
                        InlineError(message: error)
                        Button("Retry overview") { model.requestOverview(for: item.id, retry: true) }.font(.caption.weight(.semibold))
                    } else {
                        Text("Overview unavailable").font(.caption).foregroundStyle(Theme.muted)
                        Button("Retry overview") { model.requestOverview(for: item.id, retry: true) }.font(.caption.weight(.semibold))
                    }
                }
            }.padding(15).background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private var playbackInfo: some View {
        NavigationStack {
            Form {
                if let session = watch.session {
                    PlaybackMetrics(session: session, offline: watch.isPlayingOffline)
                }
                if let item = watch.item {
                    Section("Storage") {
                        if let date = localEntry?.removalDate ?? item.scheduledRemoval {
                            LabeledContent("Removes", value: date.formatted(date: .abbreviated, time: .shortened))
                        }
                        Text("Mac and iPhone copies are removed one hour after finishing or two days after first playback, whichever comes first.")
                            .font(.footnote).foregroundStyle(Theme.muted)
                    }
                }
                Section("Suggestions") {
                    Text("More like this uses YouTube search based on the current video. It isn’t your personalized YouTube watch-page feed.")
                        .font(.footnote).foregroundStyle(Theme.muted)
                }
                Section("AI overview") {
                    Text("Overviews are generated from transcripts and can include endings, outcomes, and other spoilers. They may miss context or contain mistakes.")
                        .font(.footnote).foregroundStyle(Theme.muted)
                }
            }
            .navigationTitle("Playback info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showPlaybackInfo = false } } }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }

    private var commentsPreview: some View {
        Button { showComments = true } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Comments").font(.subheadline.weight(.semibold))
                    Spacer()
                    if watch.isLoadingComments { ProgressView().controlSize(.small) }
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.muted)
                }
                if let comment = watch.commentPages.items.first {
                    Text(comment.text).font(.subheadline).lineLimit(2).foregroundStyle(Theme.muted)
                } else {
                    Text(watch.commentsError != nil ? "Comments unavailable · tap to retry" : watch.isLoadingComments ? "Loading…" : watch.comments.hasLoaded ? "No comments yet" : "View comments")
                        .font(.caption).foregroundStyle(Theme.muted)
                }
            }.padding(14).background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain)
    }

    private var suggestedVideos: some View {
        LazyVStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("More like this").font(.headline)
                Spacer()
                if watch.isLoadingSuggestions { ProgressView().controlSize(.small) }
            }.padding(.horizontal, 16)
            if let error = watch.suggestionsError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(error).font(.caption).foregroundStyle(Theme.muted)
                    Button("Retry suggestions") { watch.loadSuggestions(model: model, force: true) }
                        .font(.subheadline.weight(.semibold))
                }.padding(.horizontal, 16)
            } else if watch.suggestionPages.items.isEmpty && !watch.isLoadingSuggestions {
                Text("No suggestions available.").font(.caption).foregroundStyle(Theme.muted).padding(.horizontal, 16)
            }
            ForEach(watch.suggestionPages.items) { video in
                VideoCardLink(video: video)
            }
            if let error = watch.moreSuggestionsError {
                Text(error).font(.caption).foregroundStyle(Theme.muted).padding(.horizontal, 16)
            }
            if watch.suggestionPages.nextPageToken != nil {
                Button { watch.loadMoreSuggestions(model: model) } label: {
                    HStack {
                        Spacer()
                        if watch.isLoadingMoreSuggestions { ProgressView() }
                        else { Text(watch.moreSuggestionsError == nil ? "Show more" : "Retry") }
                        Spacer()
                    }.frame(minHeight: 44)
                }.disabled(watch.isLoadingSuggestions || watch.isLoadingMoreSuggestions)
                    .padding(.horizontal, 16)
            }
        }
        .task(id: watch.isOpening ? nil : watch.youtubeID) {
            if !watch.isOpening { watch.loadSuggestions(model: model) }
        }
    }

    private var nextControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Autoplay", isOn: $watch.autoplayNext).font(.subheadline).tint(Theme.accent)
            HStack {
                Text(watch.playbackQueue?.nextID == nil ? "End of queue" : "\(watch.playbackQueue?.remainingCount ?? 0) in queue")
                    .font(.caption).foregroundStyle(Theme.muted)
                Spacer()
                Button { watch.playNext(model: model) } label: {
                    if watch.isAdvancing { ProgressView() }
                    else { Label("Play next", systemImage: "forward.end.fill") }
                }.font(.caption.weight(.semibold)).disabled(watch.isAdvancing || watch.playbackQueue?.nextID == nil)
            }
            if let error = watch.nextError {
                InlineError(message: error)
                Button("Retry next video") { watch.playNext(model: model) }.font(.caption)
            }
        }
    }

    private func overviewStatus(_ item: QueueItem) -> String {
        if currentSummary?.isEmpty == false { return "Ready · includes spoilers" }
        if !watch.canContactOriginal(model) { return "Connect to load" }
        if model.overview(for: item.id)?.status == "ready" { return "Ready · includes spoilers" }
        if model.isRequestingOverview(for: item.id) || model.overview(for: item.id)?.isProcessing == true {
            return item.isActive ? "Waiting for download" : "Preparing…"
        }
        if model.overviewError(for: item.id) != nil || ["failed", "unavailable"].contains(model.overview(for: item.id)?.status ?? "") {
            return "Unavailable · tap for details"
        }
        return "Includes spoilers"
    }

    private func actionLabel(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon).font(.caption.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 13).padding(.vertical, 10).background(Theme.surface, in: Capsule())
    }
    private func exitFullscreen(landscape: Bool) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        // A native dismissal must work even if iOS declines the portrait request.
        // Suppress rotation-triggered reentry until portrait or an explicit tap.
        fullscreen.suppressLandscapeFullscreen = landscape || scene?.interfaceOrientation.isLandscape == true
        fullscreen.manualFullscreen = false
        if fullscreen.suppressLandscapeFullscreen {
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
        }
    }
    @MainActor private func remove(_ item: QueueItem) async {
        isDeleting = true
        watch.cancelAutomaticAdvance()
        if watch.item?.id == item.id { watch.session?.player.pause() }
        defer { isDeleting = false }
        do {
            guard let origin = watch.origin else {
                throw APIError(message: "Reconnect to the original Mac mini before deleting this video.", statusCode: 409)
            }
            try await model.removeQueueItem(item.id, expectedOrigin: origin)
            if watch.item?.id == item.id { closeWatch() }
            deletionError = nil
        } catch { deletionError = error.localizedDescription }
    }
}

/// Diagnostics subscribe only while their sheet exists; playback timing does
/// not invalidate the watch page's menus, comments, or suggested video list.
private struct PlaybackMetrics: View {
    @ObservedObject var session: PlayerSession
    let offline: Bool

    var body: some View {
        Section("Playback") {
            metric("Source", value: offline ? "This iPhone" : "Mac mini")
            metric("Speed", value: PlaybackOptions.label(session.actualRate))
            metric("Video", value: session.resolution)
            metric("Buffer ahead", value: String(format: "%.1f seconds", session.bufferedSeconds))
            metric("Bitrate", value: session.observedMbps > 0 ? String(format: "%.2f Mbps", session.observedMbps) : "—")
            metric("Stalls", value: String(session.stalls))
        }
    }

    private func metric(_ title: String, value: String) -> some View {
        HStack { Text(title).foregroundStyle(Theme.muted); Spacer(); Text(value).monospacedDigit() }
    }
}

/// Rotation and explicit expansion request native fullscreen presentation. The
/// embedded host keeps its identity through that transition and mini-player use.
struct WatchPlayerLayout<Player: View, Details: View>: View {
    @Binding var manualFullscreen: Bool
    @Binding var suppressLandscapeFullscreen: Bool
    var minimized = false
    var landscapeOverride: Bool? = nil
    var onLayoutChange: (Bool, Bool) -> Void
    @ViewBuilder var player: (Bool, Bool, EdgeInsets) -> Player
    @ViewBuilder var details: () -> Details

    init(manualFullscreen: Binding<Bool>, suppressLandscapeFullscreen: Binding<Bool> = .constant(false),
         minimized: Bool = false, landscapeOverride: Bool? = nil,
         onLayoutChange: @escaping (Bool, Bool) -> Void = { _, _ in },
         @ViewBuilder player: @escaping (Bool, Bool, EdgeInsets) -> Player,
         @ViewBuilder details: @escaping () -> Details) {
        _manualFullscreen = manualFullscreen
        _suppressLandscapeFullscreen = suppressLandscapeFullscreen
        self.minimized = minimized
        self.landscapeOverride = landscapeOverride
        self.onLayoutChange = onLayoutChange
        self.player = player
        self.details = details
    }

    var body: some View {
        GeometryReader { safeGeometry in
            // A mini-player's animated height is not the window's orientation.
            // The shared overlay supplies its stable outer viewport; standalone
            // watch pages continue to derive orientation from their own viewport.
            let landscape = !minimized && (landscapeOverride ?? (safeGeometry.size.width > safeGeometry.size.height))
            let expanded = !minimized && (manualFullscreen || (landscape && !suppressLandscapeFullscreen))
            GeometryReader { viewport in
                let inlineHeight = min(viewport.size.width * 9 / 16, viewport.size.height * 0.6)
                VStack(spacing: 0) {
                    player(expanded, landscape, safeGeometry.safeAreaInsets)
                        .frame(width: viewport.size.width,
                               height: minimized ? viewport.size.height : expanded ? viewport.size.height : inlineHeight)
                        .background(.black)
                    if !expanded && !minimized { details() }
                }.frame(width: viewport.size.width, height: viewport.size.height, alignment: .top)
            }
            .ignoresSafeArea(.container, edges: expanded ? .all : [])
            .background(.black)
            .toolbar(.hidden, for: .navigationBar)
            .toolbar(expanded ? .hidden : .visible, for: .tabBar)
            .statusBarHidden(expanded)
            .persistentSystemOverlays(expanded ? .hidden : .automatic)
            .onChange(of: landscape, initial: true) { wasLandscape, isLandscape in
                if wasLandscape && !isLandscape {
                    manualFullscreen = false
                    suppressLandscapeFullscreen = false
                }
                onLayoutChange(isLandscape, minimized)
            }
            .onChange(of: minimized, initial: true) { _, isMinimized in
                onLayoutChange(landscape, isMinimized)
            }
        }
    }
}
