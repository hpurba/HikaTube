import Foundation
import Combine
import AVFoundation
import HikaTubeCore

/// The app owns playback; expanding, minimizing, and PiP only change its presentation.
@MainActor final class PlaybackPresentation: ObservableObject {
    enum Mode { case expanded, minimized }

    @Published private(set) var watch: WatchCoordinator?
    @Published private(set) var mode: Mode = .expanded
    @Published private(set) var isPictureInPictureActive = false
    var isMinimized: Bool { mode == .minimized }
    var hasActivePlayback: Bool { watch != nil }

    private var runTask: Task<Void, Never>?
    private var scope: Scope?
    private var initialOrigin: String?
    private var initialOfflineID: UUID?

    private struct Scope: Equatable {
        let settings: UUID
        let account: UUID
        @MainActor init(_ model: AppModel) {
            settings = model.settings.revision
            account = model.account.revision
        }
    }

    func open(video: Video, model: AppModel) {
        if scope == Scope(model), watch?.youtubeID == video.id {
            restore()
            return
        }
        replace(with: WatchCoordinator(video: video), model: model)
    }

    func open(item: QueueItem, model: AppModel) {
        let origin = try? model.api.backendOrigin
        if scope == Scope(model), watch?.item?.id == item.id,
           origin != nil, (watch?.origin ?? initialOrigin) == origin {
            restore()
            return
        }
        replace(with: WatchCoordinator(item: item), model: model)
    }

    func open(offline: OfflineVideo, model: AppModel) {
        if scope == Scope(model), let watch, watch.item?.id == offline.queueID,
           watch.origin == offline.origin {
            let localURL = (watch.session?.player.currentItem?.asset as? AVURLAsset)?.url
            // A removed and re-saved copy has a new file identity. Never restore
            // a session that still holds the old, revoked local file open.
            if (watch.isPlayingOffline && localURL?.lastPathComponent == offline.fileName)
                || (watch.session == nil && initialOfflineID == offline.id) {
                restore()
                return
            }
        }
        replace(with: WatchCoordinator(offline: offline), model: model, offline: offline)
    }

    func minimize() {
        guard let watch else { return }
        watch.fullscreen.updateLayout(landscape: false, minimized: true)
        mode = .minimized
    }

    func restore() {
        guard watch != nil else { return }
        mode = .expanded
    }

    func setPictureInPictureActive(_ active: Bool, for watch: WatchCoordinator) {
        guard self.watch === watch else { return }
        isPictureInPictureActive = active
    }

    func close() {
        runTask?.cancel()
        runTask = nil
        watch?.stop()
        watch = nil
        scope = nil
        initialOrigin = nil
        initialOfflineID = nil
        mode = .expanded
        isPictureInPictureActive = false
    }

    private func replace(with next: WatchCoordinator, model: AppModel, offline: OfflineVideo? = nil) {
        close()
        scope = Scope(model)
        initialOrigin = offline?.origin ?? (try? model.api.backendOrigin)
        initialOfflineID = offline?.id
        watch = next
        // WatchView observes the coordinator directly. Forwarding its timing,
        // comments, and metadata here would invalidate every AppModel consumer
        // (including an open queue menu) while a video plays in the mini-player.
        // This task is independent of the watch view's visibility/navigation.
        runTask = Task { await next.run(model: model) }
    }
}
