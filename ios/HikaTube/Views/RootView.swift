import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab = 0
    @State private var homeScrollToTopRequest = 0
    @State private var tabBarFrame = CGRect.zero
    @StateObject private var channelNavigation = ChannelNavigation()

    private var tabSelection: Binding<Int> {
        Binding(
            get: { selectedTab },
            set: { newTab in
                if newTab == 0 && selectedTab == 0 {
                    homeScrollToTopRequest &+= 1
                }
                selectedTab = newTab
            }
        )
    }

    var body: some View {
        TabView(selection: tabSelection) {
            FeedView(scrollToTopRequest: homeScrollToTopRequest)
                .tabItem { Label("Home", systemImage: "house.fill") }.tag(0)
            QueueView()
                .tabItem { Label("Queue", systemImage: "play.rectangle.on.rectangle.fill") }
                .badge(model.activeCount).tag(1)
            NavigationStack {
                OfflineLibraryView()
                    .modifier(ChannelNavigationDestination(tab: 2))
            }
            .tabItem { Label("Downloads", systemImage: "arrow.down.circle.fill") }
            .badge(model.offline.transfers.filter(\.isActive).count).tag(2)
            LibraryView()
                .tabItem { Label("You", systemImage: "person.crop.circle") }.tag(3)
        }
        .toolbarBackground(Theme.background, for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        .background(TabBarFrameReader { tabBarFrame = $0 })
        .overlay { PlaybackOverlay(presentation: model.playbackPresentation,
                                   tabBarFrame: tabBarFrame) }
        .overlay(alignment: .top) {
            if let notice = model.downloadNotice {
                HStack(spacing: 12) {
                    if model.isAddingDownload { ProgressView().tint(.white) }
                    Text(notice).font(.subheadline)
                    Spacer(minLength: 0)
                    Button { model.downloadNotice = nil } label: {
                        Image(systemName: "xmark").frame(width: 32, height: 32)
                    }.accessibilityLabel("Dismiss download message")
                }
                .padding(12)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 16)
                .accessibilityIdentifier("download-notice")
            }
        }
        .environment(\.openChannel, { channelID in
            model.playbackPresentation.minimize()
            channelNavigation.open(channelID, tab: selectedTab)
        })
        .environmentObject(channelNavigation)
        .sheet(isPresented: $model.showSettings) { SettingsView() }
        .sheet(isPresented: $model.showAddQueue) { AddQueueView(initialSource: model.suggestedDownloadURL) }
        .task(id: settings.revision) {
            await model.account.restore()
            await model.connect()
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await model.pollQueue() }
        }
    }
}

struct AppToolbar: ToolbarContent {
    @EnvironmentObject private var model: AppModel
    var search: (() -> Void)? = nil
    var showsAdd = true
    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) { Brand().fixedSize(horizontal: true, vertical: false) }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if let search {
                Button(action: search) { Image(systemName: "magnifyingglass").font(.system(size: 21)) }
                    .accessibilityLabel("Search YouTube")
            }
            if showsAdd {
                PasteButton(payloadType: String.self) { values in
                    if let source = values.first { model.beginDownload(source: source) }
                }
                .labelStyle(.iconOnly)
                .tint(Theme.accent)
                .disabled(model.isAddingDownload)
                .accessibilityLabel("Add clipboard URL to queue")
                .accessibilityIdentifier("add-clipboard-url")
            }
            Button { model.showSettings = true } label: {
                Image(systemName: "gearshape").font(.system(size: 20))
            }
            .accessibilityLabel("Settings and connection")
        }
    }
}
