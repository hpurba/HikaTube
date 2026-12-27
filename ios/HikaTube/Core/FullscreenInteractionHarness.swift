#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import AVKit
import CoreVideo
import HikaTubeCore

/// Real watch/player presentation with isolated local media and settings. No
/// Google restore, owner credentials, remote media, or provider calls are used.
struct FullscreenInteractionHarness: View {
    @StateObject private var fixture = FullscreenHarnessState()
    @State private var tabBarFrame = CGRect.zero

    var body: some View {
        ZStack {
            if let model = fixture.model {
                TabView {
                    NavigationStack {
                        VStack(spacing: 12) {
                            Text("Fullscreen interaction fixture")
                            Text(fixture.status).font(.caption2.monospaced())
                                .accessibilityIdentifier("fullscreen-harness-state")
                        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.background)
                    }.tabItem { Label("Home", systemImage: "house.fill") }
                    NavigationStack { Text("Downloads") }
                        .tabItem { Label("Downloads", systemImage: "arrow.down.circle") }
                }
                .background(TabBarFrameReader { tabBarFrame = $0 })
                .overlay { PlaybackOverlay(presentation: model.playbackPresentation, tabBarFrame: tabBarFrame) }
                .environmentObject(model)
                .environmentObject(model.settings)
                .environmentObject(model.account)
                .environmentObject(model.playbackReports)
            } else {
                VStack {
                    ProgressView()
                    Text(fixture.status).accessibilityIdentifier("fullscreen-harness-state")
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(.white)
        .task { fixture.start() }
    }
}

@MainActor private final class FullscreenHarnessState: ObservableObject {
    @Published private(set) var model: AppModel?
    @Published private(set) var status = "Preparing local video"
    private let suite = "FullscreenInteraction-" + UUID().uuidString
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("FullscreenInteraction-" + UUID().uuidString)
    private var originalController: ObjectIdentifier?
    private var originalPlayer: ObjectIdentifier?
    private var originalItem: ObjectIdentifier?
    private var unexpectedRequests = 0
    private var session: URLSession?
    private var runTask: Task<Void, Never>?

    func start() {
        guard runTask == nil else { return }
        // UIKit fullscreen covers the SwiftUI root. Its view task must not own
        // or cancel playback/diagnostics when that root temporarily disappears.
        runTask = Task { [weak self] in await self?.run() }
    }

    private func run() async {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let entry = try Self.entry()
            let source = root.appendingPathComponent(entry.fileName)
            try await Self.makeMovie(at: source)
            var saved = entry
            saved.byteCount = Int64(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            try JSONEncoder().encode(OfflineManifest(videos: [saved]))
                .write(to: root.appendingPathComponent("manifest.json"))

            let defaults = UserDefaults(suiteName: suite)!
            // Deliberately a different origin: local watch observations remain
            // in this disposable suite and cannot be delivered to a real Mac.
            let settings = SettingsStore(defaults: defaults, configuredServer: "https://fullscreen-ui.example",
                                         readCredential: { "" }, saveCredential: { _ in })
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [FullscreenHarnessProtocol.self]
            let session = URLSession(configuration: configuration)
            self.session = session
            FullscreenHarnessProtocol.onRequest = { [weak self] in self?.unexpectedRequests += 1 }
            let model = AppModel(settings: settings,
                                 offline: OfflineLibrary(rootURL: root, sessionConfiguration: configuration),
                                 playbackDefaults: defaults)
            model.api = APIClient(settings: settings, account: model.account, session: session,
                                  credential: { "" }, accessToken: { nil },
                                  authorizePlaylistWrite: { throw CancellationError() },
                                  authorizeSubscriptionWrite: { throw CancellationError() })
            self.model = model
            model.playbackPresentation.open(offline: saved, model: model)
            model.playbackPresentation.watch?.autoplayNext = false
            defer {
                model.playbackPresentation.close()
                session.invalidateAndCancel()
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: root)
            }
            while !Task.isCancelled {
                updateDiagnostics(model)
                try await Task.sleep(for: .milliseconds(500))
            }
        } catch is CancellationError { }
        catch { status = "Fixture setup failed: " + error.localizedDescription }
    }

    private func updateDiagnostics(_ model: AppModel) {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var visited = Set<ObjectIdentifier>()
        var controllers: [AVPlayerViewController] = []
        var hosts: [NativePlayerHostController] = []
        func visit(_ controller: UIViewController) {
            guard visited.insert(ObjectIdentifier(controller)).inserted else { return }
            if let player = controller as? AVPlayerViewController { controllers.append(player) }
            if let host = controller as? NativePlayerHostController { hosts.append(host) }
            for child in controller.children { visit(child) }
            if let presented = controller.presentedViewController { visit(presented) }
        }
        for window in windows { if let root = window.rootViewController { visit(root) } }
        let playerSession = model.playbackPresentation.watch?.session
        guard let playerSession,
              let controller = controllers.first(where: { $0.player === playerSession.player }),
              let item = playerSession.player.currentItem else {
            status = "ready=0; requests=\(unexpectedRequests)"
            return
        }
        if originalController == nil {
            originalController = ObjectIdentifier(controller)
            originalPlayer = ObjectIdentifier(playerSession.player)
            originalItem = ObjectIdentifier(item)
        }
        let fullscreen = controller.presentingViewController != nil && !controller.isBeingDismissed
        let host = hosts.first(where: { $0.playerController === controller })
        let currentTime = playerSession.player.currentTime().seconds
        let value = "ready=\(playerSession.isReady ? 1 : 0); fullscreen=\(fullscreen ? 1 : 0); "
            + "fullscreenPresentations=\(host?.debugFullscreenPresentationCount ?? -1); "
            + "mini=\(model.playbackPresentation.isMinimized ? 1 : 0); playing=\(playerSession.isPlaying ? 1 : 0); "
            + "time=\(String(format: "%.2f", currentTime.isFinite ? currentTime : 0)); "
            + "controllerSame=\(originalController == ObjectIdentifier(controller) ? 1 : 0); "
            + "playerSame=\(originalPlayer == ObjectIdentifier(playerSession.player) ? 1 : 0); "
            + "itemSame=\(originalItem == ObjectIdentifier(item) ? 1 : 0); "
            + "controllers=\(controllers.count); nativeControls=\(controller.showsPlaybackControls ? 1 : 0); requests=\(unexpectedRequests)"
        if status != value { status = value }
        // Readable while AVKit's modal covers the fixture's SwiftUI label. Do
        // not make this an accessibility element or hide AVKit's descendants.
        controller.view.accessibilityValue = value
        if let host {
            let trace = host.debugFullscreenTrace.joined(separator: "\n")
            if controller.view.accessibilityLabel != trace {
                // Public XCUI label access lets teardown retain the bounded
                // lifecycle trace without expanding the clock/status value.
                controller.view.accessibilityLabel = trace
            }
        }
    }

    private static func entry() throws -> OfflineVideo {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let item = try decoder.decode(QueueItem.self, from: Data(#"{"id":"fullscreen-local","video_id":"local_fullscreen","title":"Generated fullscreen fixture","channel":"Local UI fixture","duration_seconds":300,"status":"ready","progress":1,"created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z"}"#.utf8))
        return try OfflineVideo(origin: "https://fullscreen-library.example", item: item)
    }

    /// A small, moving H.264 fixture outlasts even the maximum UI-test allowance,
    /// so idle hiding cannot pass by reaching the end. Encoding runs off main.
    nonisolated private static func makeMovie(at url: URL) async throws {
        let width = 320, height = 180, fps: Int32 = 4
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 120_000]
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { throw URLError(.cannotCreateFile) }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? URLError(.cannotCreateFile) }
        writer.startSession(atSourceTime: .zero)
        do {
            for index in 0..<(300 * Int(fps)) {
                try Task.checkCancellation()
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing else { throw writer.error ?? URLError(.cannotWriteToFile) }
                    try await Task.sleep(for: .milliseconds(5))
                }
                var buffer: CVPixelBuffer?
                guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32ARGB,
                                          nil, &buffer) == kCVReturnSuccess, let buffer else { throw URLError(.cannotCreateFile) }
                CVPixelBufferLockBaseAddress(buffer, [])
                let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
                guard let context else { CVPixelBufferUnlockBaseAddress(buffer, []); throw URLError(.cannotCreateFile) }
                context.setFillColor(CGColor(red: 0.08, green: 0.38, blue: 0.78, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
                context.setFillColor(CGColor(red: 0.95, green: 0.65, blue: 0.14, alpha: 1))
                context.fill(CGRect(x: CGFloat(index % (width - 42)), y: 60, width: 42, height: 60))
                CVPixelBufferUnlockBaseAddress(buffer, [])
                guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: fps)) else {
                    throw writer.error ?? URLError(.cannotWriteToFile)
                }
            }
            writer.endSession(atSourceTime: CMTime(seconds: 300, preferredTimescale: fps))
            input.markAsFinished()
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? URLError(.cannotWriteToFile) }
        } catch {
            writer.cancelWriting()
            throw error
        }
    }
}

private final class FullscreenHarnessProtocol: URLProtocol, @unchecked Sendable {
    @MainActor static var onRequest: (() -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Task { @MainActor in Self.onRequest?() }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() { }
}
#endif
