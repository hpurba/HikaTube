import SwiftUI
import HikaTubeCore

/// A compact playlist row with a separate menu target, matching the browsing
/// pattern used for downloaded videos without starting playback from the menu.
struct CompactVideoRowLink: View {
    let video: Video
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: GoogleAccount
    @State private var showSave = false
    @State private var openSettingsAfterSave = false

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            NavigationLink { VideoDestinationView(video: video) } label: {
                CompactVideoRow(video: video)
            }.buttonStyle(.plain)
            OverflowMenu(title: video.title, revision: video) {
                Button { model.beginDownload(source: video.watchURL?.absoluteString ?? "") } label: {
                    Label("Add to queue", systemImage: "text.badge.plus")
                }
                Button {
                    if account.isSignedIn { showSave = true } else { model.showSettings = true }
                } label: { Label("Save to playlist", systemImage: "bookmark") }
                if let url = video.watchURL {
                    ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                    Link(destination: url) { Label("Open in YouTube", systemImage: "arrow.up.right.square") }
                }
            }
            .accessibilityIdentifier("playlist-video-actions-\(video.id)")
        }
        .sheet(isPresented: $showSave, onDismiss: {
            guard openSettingsAfterSave else { return }
            openSettingsAfterSave = false
            model.showSettings = true
        }) { SaveToPlaylistView(video: video, openSettings: { openSettingsAfterSave = true }) }
    }
}

struct CompactVideoRow: View {
    let video: Video
    var thumbnailWidth: CGFloat = 132

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Thumbnail(url: video.thumbnailUrl, duration: video.durationSeconds, cornerRadius: 8)
                .frame(width: thumbnailWidth)
            VStack(alignment: .leading, spacing: 4) {
                Text(video.title).font(.subheadline.weight(.medium)).foregroundStyle(.white).lineLimit(2)
                Text(video.channel).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                let metadata = [DisplayFormat.views(video.viewCount),
                                PublishedTimeFormat.relative(publishedAt: video.publishedAt, providerText: video.publishedTimeText)]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                if !metadata.isEmpty { Text(metadata).font(.caption2).foregroundStyle(Theme.muted).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }
}
