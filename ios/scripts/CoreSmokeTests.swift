import Foundation

@main struct CoreSmokeTests {
    static func main() throws {
        let speeds = PlaybackOptions.speeds
        precondition(speeds == stride(from: 0.5, through: 5.0, by: 0.25).map { $0 })
        precondition(speeds.count == 19)
        precondition(PlaybackOptions.clampedSeek(-15, duration: 120) == 0)
        precondition(PlaybackOptions.clampedSeek(130, duration: 120) == 120)
        precondition(PlaybackOptions.clampedSeek(.nan, duration: 120) == 0)
        for host in ["localhost", "127.0.0.1", "mini.local", "10.0.0.1", "172.16.0.1", "192.168.1.1", "[::1]"] {
            _ = try URLValidation.backend("http://\(host):8765")
        }
        for url in ["http://example.com", "http://172.32.0.1", "http://0172.16.0.1", "https://user:pass@mini.local", "https://mini.local/api", "https://mini.local?token=private"] {
            precondition((try? URLValidation.backend(url)) == nil)
        }
        for url in ["http://example.com/a.mp4", "https://user:pass@example.com/a.mp4", "file:///a.mp4"] {
            precondition((try? URLValidation.media(url)) == nil)
        }
        _ = try URLValidation.media("https://media.example.com/a.mp4?signature=allowed")
        let configured = "https://mini.example.ts.net/"
        precondition(BackendConnection.initialServer(saved: "https://127.0.0.1:8765", configured: configured, simulator: false) == "https://mini.example.ts.net")
        precondition(BackendConnection.initialServer(saved: "https://other.example.ts.net", configured: configured, simulator: false) == "https://other.example.ts.net")
        precondition(BackendConnection.initialServer(saved: nil, configured: nil, simulator: false) == "")
        precondition(BackendConnection.initialServer(saved: nil, configured: nil, simulator: true) == "http://127.0.0.1:8765")
        precondition((try? BackendConnection.validate("https://127.0.0.1:8765", simulator: false)) == nil)
        precondition(BackendConnection.networkMessage(for: URLError(.serverCertificateUntrusted)).contains("certificate"))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let json = #"{"id":"job-1","video_id":"local_a1b2","title":"Licensed film","thumbnail_url":null,"duration_seconds":120.5,"status":"downloading","progress":1.4,"created_at":"2026-11-06T00:00:00Z","updated_at":"2026-11-06T00:00:00Z"}"#
        let item = try decoder.decode(QueueItem.self, from: Data(json.utf8))
        precondition(item.boundedProgress == 1 && item.isActive && item.durationSeconds == 120.5)
        precondition(DisplayFormat.duration(3675) == "1:01:15")
        precondition(DisplayFormat.duration(.nan) == "")
        var watch = PlaybackLifecycle()
        precondition(watch.observe(position: 0, monotonicTime: 0, rate: 1, playing: false) == nil)
        precondition(watch.observe(position: 0, monotonicTime: 1, rate: 1, playing: true) == nil)
        precondition(watch.observe(position: 0, monotonicTime: 2, rate: 1, playing: true) == nil)
        precondition(!watch.hasStarted)
        precondition(watch.observe(position: 0.25, monotonicTime: 2.25, rate: 1, playing: true) == .started)
        precondition(watch.reachedEnd(position: 0.25, duration: 120) == nil)
        watch.timeJumped()
        precondition(watch.reachedEnd(position: 120, duration: 120) == nil)
        _ = watch.observe(position: 119, monotonicTime: 3, rate: 1, playing: true)
        _ = watch.observe(position: 119.25, monotonicTime: 3.25, rate: 1, playing: true)
        precondition(watch.reachedEnd(position: 120, duration: 120) == .finished)
        precondition(watch.reachedEnd(position: 120, duration: 120) == nil)
        let observedAt = Date(timeIntervalSince1970: 1_794_012_345.25)
        let start = try PendingPlaybackEvent(server: "https://mini.example.com/", queueID: "a", event: .started, occurredAt: observedAt)
        let finish = try PendingPlaybackEvent(server: "https://mini.example.com/", queueID: "a", event: .finished, occurredAt: observedAt.addingTimeInterval(100))
        let restored = try JSONDecoder().decode([PendingPlaybackEvent].self, from: JSONEncoder().encode([start, finish]))
        precondition(restored == [start, finish] && restored.first?.occurredAt == observedAt)
        precondition(start.occurredAtISO8601.hasSuffix(".250Z"))
        precondition((try? PendingPlaybackEvent(server: "https://token:secret@mini.example.com", queueID: "a", event: .started)) == nil)
        let retainedJSON = #"{"id":"a","title":"Film","status":"ready","progress":1,"created_at":"2026-11-06T00:00:00Z","updated_at":"2026-11-06T00:00:00Z","first_started_at":"2026-11-06T00:00:00Z","finished_at":null,"delete_after":"2026-11-08T00:00:00.000000+00:00"}"#
        let retained = try decoder.decode(QueueItem.self, from: Data(retainedJSON.utf8))
        precondition(retained.scheduledRemoval != nil && retained.finishedAt == nil)
        let offline = APIError(message: "Network unavailable", statusCode: nil, isTransportFailure: true)
        precondition(PlaybackDeliveryRetryPolicy.shouldRetry(offline))
        precondition(PlaybackDeliveryRetryPolicy.shouldRetry(URLError(.timedOut)))
        precondition(!PlaybackDeliveryRetryPolicy.shouldRetry(APIError(message: "Invalid response", statusCode: nil)))
        precondition(!PlaybackDeliveryRetryPolicy.shouldRetry(APIError(message: "Unauthorized", statusCode: 401)))
        precondition(!PlaybackDeliveryRetryPolicy.shouldRetry(URLError(.cancelled)))
        precondition(PlaybackDeliveryRetryPolicy.shouldRetry(APIError(message: "Retry later", statusCode: 503)))
        print("HikaTube core smoke checks passed (speed range, seeking, origins, credentials, DTOs, durations, watch lifecycle, durable watch-event timestamps, removal dates, playback delivery retry classification).")
    }
}
