#if DEBUG
import SwiftUI
import AVFoundation
import CoreVideo
import Darwin

/// Developer-only live-device check. It never creates AppModel, reads the
/// phone's credentials, requests an overview, or sends playback/watch events.
/// A short-lived URL for a generated test fixture is supplied only at launch.
struct PlaybackAcceptanceView: View {
    @StateObject private var session: PlayerSession
    private let validInput: Bool
    @State private var didRun = false
    @State private var legacyAudioError: NSError?

    init() {
        let text = ProcessInfo.processInfo.environment["HIKATUBE_ACCEPTANCE_STREAM_URL"] ?? ""
        let parts = URLComponents(string: text)
        let expected = (Bundle.main.object(forInfoDictionaryKey: "HikaTubeDefaultBackendURL") as? String)
            .flatMap(URL.init(string:))?.host
        let names = parts?.queryItems?.map(\.name) ?? []
        let valid = parts?.scheme == "https" && parts?.host == expected && expected != nil
            && parts?.user == nil && parts?.password == nil
            && parts?.path.hasPrefix("/api/v1/queue/") == true && parts?.path.hasSuffix("/stream") == true
            && names.count == 2 && Set(names) == Set(["expires", "signature"])
        validInput = valid
        _session = StateObject(wrappedValue: PlayerSession(url: valid ? parts!.url! : URL(fileURLWithPath: "/dev/null")) { _ in })
    }

    var body: some View {
        NativePlayer(session: session)
            .ignoresSafeArea()
            .task { await run() }
    }

    @MainActor private func run() async {
        guard !didRun else { return }
        didRun = true
        guard validInput, let item = session.player.currentItem else { finish(passed: false, decodedFrame: false); return }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        session.player.isMuted = true
        // Measure the old configuration on this device, then start() applies
        // the corrected category. A failure here cannot block the real check.
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        } catch { legacyAudioError = error as NSError }
        session.start()
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        var decodedFrame = false
        while ProcessInfo.processInfo.systemUptime < deadline && !Task.isCancelled {
            let time = session.player.currentTime()
            if output.hasNewPixelBuffer(forItemTime: time), output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) != nil {
                decodedFrame = true
            }
            if session.error != nil || item.status == .failed { break }
            if decodedFrame && time.seconds.isFinite && time.seconds >= 1 && item.status == .readyToPlay {
                finish(passed: true, decodedFrame: true)
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        finish(passed: false, decodedFrame: decodedFrame)
    }

    @MainActor private func finish(passed: Bool, decodedFrame: Bool) {
        let item = session.player.currentItem
        let error = item?.error as NSError?
        let position = session.player.currentTime().seconds
        let result: [String: Any] = [
            "passed": passed, "decoded_video_frame": decodedFrame,
            "position_seconds": position.isFinite ? position : -1,
            "item_status": item?.status.rawValue ?? -1,
            "error_domain": error?.domain ?? "", "error_code": error?.code ?? 0,
            "session_error": session.error != nil,
            "legacy_audio_configuration_rejected": legacyAudioError != nil,
            "legacy_audio_error_domain": legacyAudioError?.domain ?? "",
            "legacy_audio_error_code": legacyAudioError?.code ?? 0,
            "time_control_status": session.player.timeControlStatus.rawValue,
            "waiting_reason": session.player.reasonForWaitingToPlay?.rawValue ?? "",
            "width": item?.presentationSize.width ?? 0, "height": item?.presentationSize.height ?? 0,
            "watch_events_sent": false, "phone_credentials_read": false
        ]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: .sortedKeys),
           let text = String(data: data, encoding: .utf8) {
            print("HIKATUBE_PLAYBACK_ACCEPTANCE " + text)
            fflush(stdout)
        }
        session.stop()
        // The console command waits for this developer-only probe to finish.
        // Normal launches never enter this branch and are relaunched afterward.
        exit(passed ? 0 : 1)
    }
}
#endif
