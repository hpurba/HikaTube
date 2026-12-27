import SwiftUI
import AVFoundation
import Network
import HikaTubeCore

/// Deliberately separate from PlayerSession: previews never report watch
/// activity, start retention, request an overview, or add a queue item.
@MainActor final class FeedPreviewPlayback: ObservableObject {
    static let shared = FeedPreviewPlayback()
    let player = AVPlayer()
    @Published private(set) var activeVideoID: String?
    @Published private(set) var networkRevision = 0
    @Published private(set) var suspensionRevision = 0
    private let monitor: NWPathMonitor?
    private let previewDelay: Duration
    private let playbackAllowed: (() -> Bool)?
    private var suspensions = Set<UUID>()
    private var generation = UUID()
    private var connected = false
    private var wifi = false
    private var constrained = false
    @Published private(set) var ownerID: UUID?
    private var requestedVideoID: String?
    private var scope: UUID?
    private var loading: Task<Void, Never>?
    private var ended: NSObjectProtocol?

    init(monitorsNetwork: Bool = true, previewDelay: Duration = .milliseconds(850),
         playbackAllowed: (() -> Bool)? = nil) {
        monitor = monitorsNetwork ? NWPathMonitor() : nil
        self.previewDelay = previewDelay
        self.playbackAllowed = playbackAllowed
        player.isMuted = true
        player.volume = 0
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.allowsExternalPlayback = false
        monitor?.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                self.connected = path.status == .satisfied
                self.wifi = path.usesInterfaceType(.wifi) && !path.isExpensive
                self.constrained = path.isConstrained
                self.networkRevision += 1
                if !self.isAllowed { self.stop() }
            }
        }
        monitor?.start(queue: DispatchQueue(label: "app.hikatube.preview-network"))
        ended = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem,
                      self.activeVideoID != nil else { return }
                let request = self.generation
                let completed = await self.player.seek(to: .zero)
                guard completed, self.generation == request, item === self.player.currentItem,
                      self.activeVideoID != nil, self.isAllowed else { return }
                self.player.play()
            }
        }
    }

    deinit {
        monitor?.cancel()
        if let ended { NotificationCenter.default.removeObserver(ended) }
    }

    private var isAllowed: Bool {
        guard suspensions.isEmpty else { return false }
        if let playbackAllowed { return playbackAllowed() }
        let mode = FeedPreviewMode(rawValue: UserDefaults.standard.string(forKey: "feedPreviewMode") ?? "wifi") ?? .wifi
        return mode.allowsPlayback(connected: connected, wifi: wifi, constrained: constrained)
            && !UIAccessibility.isReduceMotionEnabled && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    func select(_ id: String?, owner: UUID, api: APIClient, revision: UUID) {
        select(id, owner: owner, revision: revision) { try await api.previewURL($0) }
    }

    /// The resolver seam keeps lifecycle tests independent of the backend and
    /// confirms that preview selection can only request an ephemeral URL.
    func select(_ id: String?, owner: UUID, revision: UUID,
                resolve: @escaping (String) async throws -> URL) {
        guard isAllowed, let id else { stop(owner: owner); return }
        guard self.ownerID != owner || requestedVideoID != id || scope != revision else { return }
        stop()
        self.ownerID = owner
        requestedVideoID = id
        scope = revision
        let request = generation
        loading = Task { [weak self] in
            do {
                // A scrolling card isn't a request to fetch video. Wait until
                // the same thumbnail stays in view before resolving its stream.
                guard let delay = self?.previewDelay else { return }
                try await Task.sleep(for: delay)
                guard let self, self.ownerID == owner, self.requestedVideoID == id,
                      self.scope == revision, self.generation == request else { return }
                guard self.isAllowed else { self.stop(owner: owner); return }
                let url = try await resolve(id)
                try Task.checkCancellation()
                guard self.ownerID == owner, self.requestedVideoID == id, self.scope == revision,
                      self.generation == request, self.isAllowed else { return }
                let item = AVPlayerItem(url: url)
                item.preferredForwardBufferDuration = 3
                item.preferredPeakBitRate = 700_000
                self.player.replaceCurrentItem(with: item)
                self.activeVideoID = id
                self.player.play()
            } catch {
                // Unsupported previews retain the thumbnail. Opening the video
                // remains the normal, explicit playback action.
            }
        }
    }

    /// Sheets may leave feed geometry alive; stopping once is not sufficient.
    func setSuspended(_ suspended: Bool, for id: UUID) {
        let changed = suspended ? suspensions.insert(id).inserted : suspensions.remove(id) != nil
        guard changed else { return }
        if suspended { stop() }
        suspensionRevision += 1
    }

    func stop(owner: UUID? = nil) {
        guard owner == nil || owner == self.ownerID else { return }
        generation = UUID()
        loading?.cancel()
        loading = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        activeVideoID = nil
        requestedVideoID = nil
        self.ownerID = nil
        scope = nil
    }
}

struct FeedPreviewFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct FeedPreviewViewport: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

struct FeedPreviewSurface: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PreviewLayerView { PreviewLayerView() }
    func updateUIView(_ view: PreviewLayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
    static func dismantleUIView(_ view: PreviewLayerView, coordinator: ()) { view.playerLayer.player = nil }

    final class PreviewLayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        private var ready: NSKeyValueObservation?
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isUserInteractionEnabled = false
            playerLayer.videoGravity = .resizeAspectFill
            playerLayer.opacity = 0
            ready = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
                Task { @MainActor in layer.opacity = layer.isReadyForDisplay ? 1 : 0 }
            }
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
}

private struct FeedPreviewOwnerKey: EnvironmentKey { static let defaultValue: UUID? = nil }
extension EnvironmentValues {
    var feedPreviewOwner: UUID? {
        get { self[FeedPreviewOwnerKey.self] }
        set { self[FeedPreviewOwnerKey.self] = newValue }
    }
}
