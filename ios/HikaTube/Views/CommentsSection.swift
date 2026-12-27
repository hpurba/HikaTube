import SwiftUI
import HikaTubeCore

struct CommentsSection: View {
    @ObservedObject var comments: CommentsCoordinator
    let videoID: String?
    var openSettings: (() -> Void)? = nil
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var account: GoogleAccount

    private var identity: String { "\(videoID ?? "")|\(settings.revision)|\(account.revision)" }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 22) {
            if videoID == nil {
                Text("Comments aren’t available for this video.").font(.subheadline).foregroundStyle(Theme.muted)
            } else {
                HStack(spacing: 8) {
                    ForEach(WatchCommentOrder.allCases, id: \.self) { order in
                        FeedChip(title: order.title, selected: comments.order == order) {
                            comments.setOrder(order, videoID: videoID, model: model)
                        }
                    }
                    Spacer()
                    if comments.isLoading { ProgressView() }
                }
                if let error = comments.error {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(error).font(.subheadline).foregroundStyle(Theme.muted)
                        HStack {
                            Button("Retry") { comments.load(videoID: videoID, model: model, force: true) }
                            Button("Settings") {
                                if let openSettings { openSettings() } else { model.showSettings = true }
                            }
                        }.font(.subheadline.weight(.semibold))
                    }
                } else if comments.hasLoaded && comments.pages.items.isEmpty {
                    Text("No comments yet.").font(.subheadline).foregroundStyle(Theme.muted)
                }
                ForEach(Array(comments.pages.items.enumerated()), id: \.element.id) { index, comment in
                    CommentRow(comment: comment)
                        .onAppear {
                            guard FeedPagination.shouldPrefetch(visibleIndex: index, itemCount: comments.pages.items.count),
                                  comments.moreError == nil else { return }
                            comments.loadMore(videoID: videoID, model: model)
                        }
                }
                if let error = comments.moreError {
                    Text(error).font(.caption).foregroundStyle(Theme.muted)
                }
                if comments.pages.nextPageToken != nil {
                    Button { comments.loadMore(videoID: videoID, model: model) } label: {
                        HStack {
                            Spacer()
                            if comments.isLoadingMore { ProgressView() }
                            else { Text(comments.moreError == nil ? "Show more" : "Retry") }
                            Spacer()
                        }.frame(minHeight: 44)
                    }.disabled(comments.isLoading || comments.isLoadingMore)
                }
            }
        }
        .task(id: identity) { comments.load(videoID: videoID, model: model) }
        .onDisappear { comments.stop() }
    }
}

private struct CommentRow: View {
    let comment: VideoComment
    @State private var expanded = false
    private var canExpand: Bool { comment.text.count > 250 || comment.text.filter({ $0 == "\n" }).count >= 4 }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AsyncImage(url: comment.authorThumbnailUrl.flatMap(URL.init(string:))) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Circle().fill(Theme.surface).overlay {
                    Text(String(comment.author.prefix(1)).uppercased()).font(.subheadline.weight(.semibold))
                }
            }.frame(width: 34, height: 34).clipShape(Circle()).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 7) {
                Text([comment.author, PublishedTimeFormat.relative(publishedAt: comment.publishedAt)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(Theme.muted)
                Text(comment.text).font(.subheadline).lineSpacing(3).lineLimit(canExpand && !expanded ? 5 : nil).textSelection(.enabled)
                if canExpand {
                    Button(expanded ? "Show less" : "Read more") { expanded.toggle() }
                        .font(.caption.weight(.semibold)).foregroundStyle(Theme.muted)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
