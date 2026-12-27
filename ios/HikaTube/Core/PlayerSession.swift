import AVKit
import CoreMedia
import SwiftUI
import HikaTubeCore

@MainActor final class PlayerSession: ObservableObject {
    let player: AVPlayer
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var selectedSpeed: Double = 1
    @Published private(set) var actualRate: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = true
    @Published private(set) var isReady = false
    @Published private(set) var canFastForward = false
    @Published private(set) var bufferedSeconds: Double = 0
    @Published private(set) var resolution = "—"
    @Published private(set) var observedMbps: Double = 0
    @Published private(set) var stalls = 0
    @Published private(set) var error: String?
    @Published private(set) var completedVideoCount = 0
    private(set) var endNotificationCount = 0
    private(set) var timeJumpNotificationCount = 0
    private(set) var preservedEndpointJumpCount = 0
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var notificationObservers: [NSObjectProtocol] = []
    private var lifecycle = PlaybackLifecycle()
    private var reportPlayback: (PlaybackEvent) -> Void
    private var isObserving = true
    private var reachedCurrentEnd = false

    init(url: URL, reportPlayback: @escaping (PlaybackEvent) -> Void) {
        self.reportPlayback = reportPlayback
        player = AVPlayer()
        player.allowsExternalPlayback = true
        player.automaticallyWaitsToMinimizeStalling = true
        player.defaultRate = 1
        replace(url: url, reportPlayback: reportPlayback, autoplay: false)
    }

    private func observeTimeIfNeeded() {
        guard timeObserver == nil else { return }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
    }

    func replace(url: URL, reportPlayback: @escaping (PlaybackEvent) -> Void, autoplay: Bool = true) {
        clearItemObservers()
        self.reportPlayback = reportPlayback
        lifecycle = PlaybackLifecycle()
        reachedCurrentEnd = false
        endNotificationCount = 0
        timeJumpNotificationCount = 0
        preservedEndpointJumpCount = 0
        isObserving = true
        currentTime = 0
        duration = 0
        actualRate = 0
        isReady = false
        canFastForward = false
        isPlaying = false
        isBuffering = true
        bufferedSeconds = 0
        resolution = "—"
        observedMbps = 0
        stalls = 0
        error = nil
        observeTimeIfNeeded()
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .spectral
        // Keep a small, bounded window of upcoming network media ready rather
        // than relying on an unbounded/default buffering decision. Local files
        // need no network preloading. This is a preference, not a bandwidth guarantee.
        item.preferredForwardBufferDuration = url.isFileURL ? 0 : 8
        player.replaceCurrentItem(with: item)
        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self, weak item] _, _ in
            Task { @MainActor in
                guard let self, let item, self.player.currentItem === item else { return }
                self.update()
            }
        }
        notificationObservers.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: item, queue: .main) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.isObserving, self.player.currentItem === item else { return }
                self.timeJumpNotificationCount += 1
                if self.lifecycle.timeJumped(position: item.currentTime().seconds, duration: item.duration.seconds,
                                             monotonicTime: ProcessInfo.processInfo.systemUptime,
                                             rate: max(self.selectedSpeed, Double(self.player.rate))) {
                    self.preservedEndpointJumpCount += 1
                }
            }
        })
        notificationObservers.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.isObserving, self.player.currentItem === item else { return }
                self.endNotificationCount += 1
                guard !self.reachedCurrentEnd else { return }
                if let event = self.lifecycle.reachedEnd(position: item.currentTime().seconds, duration: item.duration.seconds) {
                    self.reachedCurrentEnd = true
                    self.reportPlayback(event)
                    self.completedVideoCount += 1
                }
            }
        })
        if autoplay { start() }
    }

    /// Bounded, credential-free state included in native-test failures.
    var playbackDiagnostics: String {
        let item = player.currentItem
        return "position=\(item?.currentTime().seconds ?? .nan), duration=\(item?.duration.seconds ?? .nan), rate=\(player.rate), control=\(player.timeControlStatus.rawValue), itemStatus=\(item?.status.rawValue ?? -1), started=\(lifecycle.hasStarted), finished=\(lifecycle.hasFinished), endNotifications=\(endNotificationCount), timeJumps=\(timeJumpNotificationCount), preservedEndpointJumps=\(preservedEndpointJumpCount), completed=\(completedVideoCount), playerError=\(player.error != nil), itemError=\(item?.error != nil)"
    }

    private func clearItemObservers() {
        statusObserver?.invalidate()
        statusObserver = nil
        notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }
        notificationObservers.removeAll()
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        statusObserver?.invalidate()
        notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    var availableSpeeds: [Double] { PlaybackOptions.speeds.filter { $0 <= 2 || canFastForward } }

    func start() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
            player.playImmediately(atRate: Float(selectedSpeed))
        } catch { self.error = "Audio playback could not start: \(error.localizedDescription)" }
    }

    func stop() {
        isObserving = false
        player.pause()
        // Explicit close/replacement owns teardown; minimizing and PiP keep this session alive.
        if let timeObserver { player.removeTimeObserver(timeObserver); self.timeObserver = nil }
        clearItemObservers()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    /// Revoke an expired or removed local file even when AVKit owns fullscreen.
    func stop(error message: String) {
        stop()
        player.replaceCurrentItem(with: nil)
        isReady = false
        isPlaying = false
        isBuffering = false
        error = message
    }

    func togglePlayback() {
        if player.timeControlStatus == .paused {
            if duration > 0 && currentTime >= duration - 0.1 { seek(to: 0) }
            player.playImmediately(atRate: Float(selectedSpeed))
        } else { player.pause() }
        update()
    }

    func speed(_ value: Double) {
        guard PlaybackOptions.speeds.contains(value), isReady else { return }
        guard value <= 2 || canFastForward else {
            error = "This media does not support playback faster than 2× on this device."
            return
        }
        let wasPlaying = player.timeControlStatus != .paused
        selectedSpeed = value
        player.defaultRate = Float(value)
        if wasPlaying { player.rate = Float(value) }
        error = nil
        update()
    }

    func skip(_ seconds: Double) { seek(to: currentTime + seconds) }
    func seek(to seconds: Double) {
        lifecycle.timeJumped()
        let target = PlaybackOptions.clampedSeek(seconds, duration: duration)
        player.currentItem?.cancelPendingSeeks()
        // Sample-exact decoding adds avoidable work for ordinary viewing seeks.
        let tolerance = CMTime(seconds: 0.25, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance)
        currentTime = target
    }

    private func update() {
        guard isObserving, let item = player.currentItem else { return }
        publish(\.isReady, item.status == .readyToPlay)
        publish(\.canFastForward, isReady && item.canPlayFastForward)
        if isReady && selectedSpeed > 2 && !canFastForward {
            selectedSpeed = 2
            player.defaultRate = 2
            if player.timeControlStatus != .paused { player.rate = 2 }
        }
        let position = player.currentTime().seconds
        let length = item.duration.seconds
        publish(\.currentTime, position.isFinite ? max(0, position) : 0)
        publish(\.duration, length.isFinite ? max(0, length) : 0)
        publish(\.actualRate, item.timebase.map { CMTimebaseGetRate($0) }
            ?? (player.timeControlStatus == .playing ? Double(player.rate) : 0))
        publish(\.selectedSpeed, Double(player.defaultRate))
        publish(\.isPlaying, player.timeControlStatus != .paused)
        publish(\.isBuffering, player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        if let event = lifecycle.observe(position: currentTime, monotonicTime: ProcessInfo.processInfo.systemUptime,
                                         rate: max(actualRate, Double(player.rate), selectedSpeed),
                                         playing: isReady && (player.timeControlStatus == .playing || player.isExternalPlaybackActive)) {
            reportPlayback(event)
        }
        if item.status == .failed {
            publish(\.error, "This stream could not be played. Retry playback to request a fresh stream link. Check your connection to the Mac mini.")
        }
        let ends = item.loadedTimeRanges.map { $0.timeRangeValue }.map { $0.start.seconds + $0.duration.seconds }.filter(\.isFinite)
        publish(\.bufferedSeconds, max(0, (ends.max() ?? 0) - currentTime))
        let size = item.presentationSize
        if size.width > 0 { publish(\.resolution, "\(Int(size.width)) × \(Int(size.height))") }
        if let event = item.accessLog()?.events.last {
            publish(\.observedMbps, max(0, event.observedBitrate / 1_000_000))
            publish(\.stalls, event.numberOfStalls)
        }
    }

    private func publish<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<PlayerSession, Value>, _ value: Value) {
        guard self[keyPath: keyPath] != value else { return }
        self[keyPath: keyPath] = value
    }
}
