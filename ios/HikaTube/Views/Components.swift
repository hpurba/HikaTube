import SwiftUI
import HikaTubeCore

public enum Theme {
    static let background = Color(white: 0.06)
    static let surface = Color(white: 0.15)
    static let accent = Color(red: 1, green: 0.12, blue: 0.20)
    static let mint = Color(red: 0.48, green: 0.88, blue: 0.73)
    static let muted = Color(white: 0.67)
}

struct Brand: View {
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "play.rectangle.fill")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(Theme.accent)
            Text("HikaTube").font(.system(size: 22, weight: .bold)).tracking(-0.8)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("HikaTube")
    }
}

struct StatusPill: View {
    let status: QueueStatus
    var body: some View {
        Label(status.label, systemImage: symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(color.opacity(0.12), in: Capsule())
    }
    private var color: Color {
        switch status {
        case .ready: return Theme.mint
        case .failed: return Theme.accent
        case .queued: return Theme.muted
        case .downloading: return .orange
        }
    }
    private var symbol: String {
        switch status {
        case .ready: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle"
        case .queued: return "clock"
        case .downloading: return "arrow.down.circle"
        }
    }
}

struct Thumbnail: View {
    let url: String?
    var duration: Double? = nil
    var cornerRadius: CGFloat = 8
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Rectangle().fill(Theme.surface)
                .overlay {
                    Image(systemName: "play.rectangle")
                        .font(.system(size: 36, weight: .light)).foregroundStyle(Theme.muted.opacity(0.45))
                }
            if let url, let value = URL(string: url), value.scheme == "https" || value.scheme == "http" {
                AsyncImage(url: value) { image in image.resizable().scaledToFill() }
                placeholder: { Color.clear }
            }
            if !DisplayFormat.duration(duration).isEmpty {
                Text(DisplayFormat.duration(duration))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 5).padding(.vertical, 3)
                    .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 4))
                    .padding(8)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .contentShape(Rectangle())
        .accessibilityHidden(true)
    }
}

struct EmptyState: View {
    let icon: String
    let title: String
    let message: String
    var action: String? = nil
    var perform: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 17) {
            Image(systemName: icon)
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(Theme.accent)
                .frame(width: 80, height: 80)
                .background(Theme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 26))
            Text(title).font(.title3.weight(.bold))
            Text(message).font(.subheadline).foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center).lineSpacing(4).frame(maxWidth: 330)
            if let action, let perform {
                Button(action, action: perform).buttonStyle(PrimaryButtonStyle()).padding(.top, 3)
            }
        }
        .frame(maxWidth: .infinity).padding(.horizontal, 25).padding(.vertical, 42)
    }
}

struct InlineError: View {
    let message: String
    var body: some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.footnote).foregroundStyle(.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .accessibilityLabel("Error. \(message)")
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold)).foregroundStyle(.black)
            .padding(.horizontal, 22).padding(.vertical, 13)
            .background(Color.white.opacity(configuration.isPressed ? 0.7 : 1), in: Capsule())
    }
}

/// Keep the native action tree stable while unrelated parent state changes.
/// Revision must include every value that changes a label, enabled action or
/// captured action target, but should exclude playback/download progress.
struct OverflowMenu<Revision: Equatable, Content: View>: View {
    let title: String
    var vertical = false
    let revision: Revision
    @ViewBuilder var content: Content

    var body: some View {
        StableActionMenu(revision: OverflowMenuRevision(title: title, vertical: vertical, actions: revision)) {
            content
        } label: {
            Image(systemName: "ellipsis")
                .rotationEffect(.degrees(vertical ? 90 : 0))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .fixedSize()
        .accessibilityLabel("More options for \(title)")
    }
}

private struct OverflowMenuRevision<Actions: Equatable>: Equatable {
    let title: String
    let vertical: Bool
    let actions: Actions
}

/// Closures and ViewBuilder content change identity on every parent update.
/// Comparing their explicit action state keeps UIKit's presented commands alive.
struct StableActionMenu<Revision: Equatable, Content: View, MenuLabel: View>: View {
    let revision: Revision
    let content: Content
    let label: MenuLabel

    init(revision: Revision, @ViewBuilder content: () -> Content, @ViewBuilder label: () -> MenuLabel) {
        self.revision = revision
        self.content = content()
        self.label = label()
    }

    var body: some View {
        StableActionMenuContent(revision: revision, content: content, label: label).equatable()
    }
}

private struct StableActionMenuContent<Revision: Equatable, Content: View, MenuLabel: View>: View, Equatable {
    let revision: Revision
    let content: Content
    let label: MenuLabel

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.revision == rhs.revision }

    var body: some View { Menu { content } label: { label } }
}

struct SectionHeading: View {
    let eyebrow: String
    let title: String
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.title2.bold())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Playback, channel navigation, and overflow actions have separate hit areas.
struct VideoCardLink: View {
    let video: Video
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: GoogleAccount
    @Environment(\.feedPreviewOwner) private var previewOwner
    @ObservedObject private var preview = FeedPreviewPlayback.shared
    @State private var showSave = false
    @State private var openSettingsAfterSave = false
    @State private var previewSuspension = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: openVideo) {
                Thumbnail(url: video.thumbnailUrl, duration: video.durationSeconds, cornerRadius: 0)
                    .overlay {
                        if let previewOwner, preview.ownerID == previewOwner, preview.activeVideoID == video.id {
                            FeedPreviewSurface(player: preview.player)
                                .clipped().allowsHitTesting(false)
                                .overlay(alignment: .topTrailing) {
                                    Image(systemName: "speaker.slash.fill").font(.caption)
                                        .padding(8).background(.black.opacity(0.55), in: Circle()).padding(10)
                                        .accessibilityLabel("Muted preview")
                                }
                        }
                    }
            }.buttonStyle(.plain).accessibilityLabel("Play \(video.title)")
                .background {
                    if previewOwner != nil {
                        GeometryReader { geometry in
                            Color.clear.preference(key: FeedPreviewFrames.self, value: [video.id: geometry.frame(in: .global)])
                        }
                    }
                }
            HStack(alignment: .top, spacing: 10) {
                if let channelID = video.navigableChannelID {
                    ChannelNavigationLink(channelID: channelID) {
                        ChannelAvatar(title: video.channel, thumbnailURL: video.channelThumbnailUrl, size: 36)
                    }.buttonStyle(.plain).accessibilityLabel("Open \(video.channel) channel")
                } else { ChannelAvatar(title: video.channel, thumbnailURL: video.channelThumbnailUrl, size: 36) }
                VStack(alignment: .leading, spacing: 5) {
                    Button(action: openVideo) {
                        Text(video.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                            .foregroundStyle(.white).frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                    if let channelID = video.navigableChannelID {
                        ChannelNavigationLink(channelID: channelID) { metadata }
                            .buttonStyle(.plain)
                    } else { metadata }
                }
                OverflowMenu(title: video.title, revision: video) {
                    Button { model.beginDownload(source: video.watchURL?.absoluteString ?? "") } label: {
                        Label("Add to queue", systemImage: "text.badge.plus")
                    }
                    Button {
                        preview.stop()
                        if account.isSignedIn { showSave = true } else { model.showSettings = true }
                    } label: { Label("Save to playlist", systemImage: "bookmark") }
                    if let url = video.watchURL {
                        ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                        Link(destination: url) { Label("Open in YouTube", systemImage: "arrow.up.right.square") }
                    }
                }
                .accessibilityIdentifier("video-actions-\(video.id)")
            }.padding(.horizontal, 12)
        }
        .sheet(isPresented: $showSave, onDismiss: {
            guard openSettingsAfterSave else { return }
            openSettingsAfterSave = false
            model.showSettings = true
        }) { SaveToPlaylistView(video: video, openSettings: { openSettingsAfterSave = true }) }
        .onChange(of: showSave) { _, value in preview.setSuspended(value, for: previewSuspension) }
        .onDisappear { preview.setSuspended(false, for: previewSuspension) }
    }

    private var metadata: some View {
        let published = PublishedTimeFormat.relative(publishedAt: video.publishedAt, providerText: video.publishedTimeText)
        return Text([video.channel, DisplayFormat.views(video.viewCount), published].compactMap { $0 }.joined(separator: " · "))
            .font(.caption).foregroundStyle(Theme.muted).lineLimit(2)
    }

    private func openVideo() {
        preview.stop()
        model.playbackPresentation.open(video: video, model: model)
    }
}

struct FeedChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? .black : .white)
                .padding(.horizontal, 13).padding(.vertical, 8)
                .background(selected ? Color.white : Theme.surface, in: RoundedRectangle(cornerRadius: 8))
                .frame(minHeight: 44)
        }.buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
