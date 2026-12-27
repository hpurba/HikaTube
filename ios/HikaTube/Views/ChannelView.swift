import SwiftUI
import HikaTubeCore

struct ChannelView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var account: GoogleAccount
    @StateObject private var channel: ChannelCoordinator
    @State private var showAbout = false
    @State private var confirmUnsubscribe = false
    @State private var unsubscribeIdentity: String?

    init(channelID: String) {
        _channel = StateObject(wrappedValue: ChannelCoordinator(channelID: channelID))
    }

    private var identity: String { "\(settings.revision)|\(account.revision)|\(model.isConnected)" }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                if let details = channel.channel {
                    header(details)
                    HStack(spacing: 8) {
                        FeedChip(title: "Recent", selected: channel.order == "recent") {
                            Task { await channel.setOrder("recent", model: model) }
                        }
                        FeedChip(title: "Popular", selected: channel.order == "popular") {
                            Task { await channel.setOrder("popular", model: model) }
                        }
                        Spacer()
                    }.padding(.horizontal, 16)
                }
                if channel.isLoading && channel.pages.items.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 40)
                        .accessibilityLabel("Loading channel videos")
                }
                if let error = channel.error {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(error).font(.subheadline).foregroundStyle(Theme.muted)
                        Button("Retry") { Task { await channel.load(model: model) } }
                    }.padding(.horizontal, 16)
                } else if !channel.isLoading && channel.channel != nil && channel.pages.items.isEmpty {
                    Text("No videos available.").font(.subheadline).foregroundStyle(Theme.muted).padding(.horizontal, 16)
                }
                ForEach(channel.pages.items) { video in VideoCardLink(video: video) }
                if let error = channel.moreError {
                    Text(error).font(.caption).foregroundStyle(Theme.muted).padding(.horizontal, 16)
                }
                if channel.pages.nextPageToken != nil {
                    Button { Task { await channel.loadMore(model: model) } } label: {
                        HStack {
                            Spacer()
                            if channel.isLoadingMore { ProgressView() }
                            else { Text(channel.moreError == nil ? "Show more" : "Retry") }
                            Spacer()
                        }.frame(minHeight: 44)
                    }.disabled(channel.isLoading || channel.isLoadingMore).padding(.horizontal, 16)
                }
            }.padding(.bottom, 24)
        }
        .background(Theme.background)
        .navigationTitle(channel.channel?.title ?? "Channel")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar, .tabBar)
        .task(id: identity) { await channel.load(model: model) }
        .refreshable { await channel.load(model: model) }
        .onChange(of: identity) { _, _ in confirmUnsubscribe = false; unsubscribeIdentity = nil }
        .confirmationDialog("Unsubscribe from \(channel.channel?.title ?? "this channel")?",
                            isPresented: $confirmUnsubscribe, titleVisibility: .visible) {
            Button("Unsubscribe", role: .destructive) {
                guard unsubscribeIdentity == identity, channel.subscribed == true else { return }
                Task { await channel.toggleSubscription(model: model) }
            }
        }
    }

    private func header(_ details: Channel) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let value = details.bannerUrl, let url = URL(string: value), url.scheme == "https" {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: { Theme.surface }
                .frame(height: 112).clipped().accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 16) {
                    ChannelAvatar(title: details.title, thumbnailURL: details.thumbnailUrl, size: 80)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(details.title).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                        if let handle = details.customUrl, !handle.isEmpty {
                            Text(handle).font(.subheadline).foregroundStyle(Theme.muted)
                        }
                        let counts = [details.subscriberCount.map { "\($0.formatted(.number.notation(.compactName))) subscribers" },
                                      details.videoCount.map { "\($0.formatted()) videos" }].compactMap { $0 }
                        if !counts.isEmpty { Text(counts.joined(separator: " · ")).font(.caption).foregroundStyle(Theme.muted) }
                    }
                }
                subscriptionButton
                if let error = channel.subscriptionError {
                    HStack(alignment: .top, spacing: 10) {
                        Text(error).font(.caption).foregroundStyle(Theme.muted)
                        Spacer(minLength: 8)
                        Button("Retry") { Task { await channel.refreshSubscription(model: model) } }.font(.caption.weight(.semibold))
                            .disabled(channel.isUpdatingSubscription)
                    }
                }
                if let description = details.description, !description.isEmpty {
                    DisclosureGroup("About", isExpanded: $showAbout) {
                        Text(description).font(.subheadline).foregroundStyle(Theme.muted)
                            .lineSpacing(3).textSelection(.enabled).padding(.top, 8)
                    }.font(.subheadline.weight(.semibold))
                }
            }.padding(.horizontal, 16).padding(.top, details.bannerUrl == nil ? 16 : 0)
        }
    }

    @ViewBuilder private var subscriptionButton: some View {
        if !account.isSignedIn {
            Button("Sign in to subscribe") { model.showSettings = true }
                .buttonStyle(PrimaryButtonStyle())
        } else if let subscribed = channel.subscribed {
            Button {
                if subscribed { unsubscribeIdentity = identity; confirmUnsubscribe = true }
                else { Task { await channel.toggleSubscription(model: model) } }
            } label: {
                HStack(spacing: 8) {
                    if channel.isUpdatingSubscription { ProgressView().tint(subscribed ? .white : .black) }
                    else if subscribed { Image(systemName: "checkmark") }
                    Text(subscribed ? "Subscribed" : "Subscribe")
                    if subscribed { Image(systemName: "chevron.down").font(.caption) }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(subscribed ? Color.white : .black)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(subscribed ? Theme.surface : .white, in: Capsule())
            }.buttonStyle(.plain).disabled(channel.isUpdatingSubscription)
        } else {
            Button { Task { await channel.refreshSubscription(model: model) } } label: {
                HStack {
                    if channel.isLoadingSubscription { ProgressView() }
                    Text("Check subscription")
                }.font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                    .background(Theme.surface, in: Capsule())
            }.buttonStyle(.plain).disabled(channel.isLoadingSubscription || channel.isUpdatingSubscription)
        }
    }
}

/// Channel identity is navigable only when the provider supplied its canonical ID.
struct ChannelIdentityLink: View {
    let channelID: String?
    let title: String
    let thumbnailURL: String?
    var avatarSize: CGFloat = 36

    var body: some View {
        if let channelID, Channel.isValidID(channelID) {
            ChannelNavigationLink(channelID: channelID) { identity }
                .buttonStyle(.plain).accessibilityLabel("Open \(title) channel")
        } else { identity }
    }

    private var identity: some View {
        HStack(spacing: 10) {
            ChannelAvatar(title: title, thumbnailURL: thumbnailURL, size: avatarSize)
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(2)
        }.contentShape(Rectangle())
    }
}

struct ChannelAvatar: View {
    let title: String
    let thumbnailURL: String?
    var size: CGFloat = 36

    var body: some View {
        ZStack {
            Circle().fill(Theme.surface)
            Text(String(title.prefix(1)).uppercased()).font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(.white)
            if let value = thumbnailURL, let url = URL(string: value), url.scheme == "https" {
                AsyncImage(url: url) { image in image.resizable().scaledToFill() }
                placeholder: { Color.clear }
            }
        }.frame(width: size, height: size).clipShape(Circle()).accessibilityHidden(true)
    }
}

private struct OpenChannelKey: EnvironmentKey {
    static let defaultValue: ((String) -> Void)? = nil
}

extension EnvironmentValues {
    var openChannel: ((String) -> Void)? {
        get { self[OpenChannelKey.self] }
        set { self[OpenChannelKey.self] = newValue }
    }
}

/// Root navigation sits beneath the persistent player, so opening a channel
/// minimizes playback without removing or recreating AVKit's controller.
struct ChannelNavigationLink<Label: View>: View {
    let channelID: String
    @ViewBuilder var label: () -> Label
    @Environment(\.openChannel) private var openChannel

    var body: some View {
        if let openChannel {
            Button { openChannel(channelID) } label: { label() }
        } else {
            NavigationLink { ChannelView(channelID: channelID) } label: { label() }
        }
    }
}

@MainActor final class ChannelNavigation: ObservableObject {
    struct Route: Identifiable, Hashable {
        let id = UUID()
        let channelID: String
    }
    @Published var destinations: [Int: Route] = [:]

    func open(_ channelID: String, tab: Int) {
        guard Channel.isValidID(channelID) else { return }
        destinations[tab] = Route(channelID: channelID)
    }
}

struct ChannelNavigationDestination: ViewModifier {
    let tab: Int
    @EnvironmentObject private var navigation: ChannelNavigation

    func body(content: Content) -> some View {
        content.navigationDestination(item: Binding(
            get: { navigation.destinations[tab] },
            set: { navigation.destinations[tab] = $0 }
        )) { route in ChannelView(channelID: route.channelID) }
    }
}
