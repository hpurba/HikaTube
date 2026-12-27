import Foundation
import Combine
import HikaTubeCore

/// App-owned delivery survives player dismissal. iOS may suspend a background
/// app, so undelivered events are durable and retried on the next foreground run.
@MainActor final class PlaybackReporter: ObservableObject {
    @Published private(set) var pending: [PendingPlaybackEvent]
    @Published private(set) var warning: String?
    private let api: APIClient
    private let defaults: UserDefaults
    private let storageKey = "pendingPlaybackEvents.v1"
    private var delivery: Task<Void, Never>?
    private var blocked = Set<UUID>()
    private var nextRetry = Date.distantPast
    private var lastFailure: String?

    init(api: APIClient, settings: SettingsStore, defaults: UserDefaults = .standard) {
        self.api = api
        self.defaults = defaults
        pending = defaults.data(forKey: storageKey)
            .flatMap { try? JSONDecoder().decode([PendingPlaybackEvent].self, from: $0) } ?? []
        if !pending.isEmpty {
            warning = "Playback activity is waiting to sync. Keep HikaTube open and connected to your Mac so automatic removal can be scheduled."
        }
    }

    func record(queueID: String, event: PlaybackEvent, server: String) {
        do {
            let record = try PendingPlaybackEvent(server: server, queueID: queueID, event: event)
            if !pending.contains(where: { $0.server == record.server && $0.queueID == queueID && $0.event == event }) {
                pending.append(record)
                persist()
            }
            retryPending(force: true)
        } catch {
            warning = "Playback activity could not be saved for automatic removal. Check the backend URL in Settings."
        }
    }

    func retryPending(force: Bool = false) {
        guard delivery == nil else { return }
        if force { blocked.removeAll(); nextRetry = .distantPast }
        guard !pending.isEmpty, Date() >= nextRetry else { return }
        delivery = Task { [weak self] in
            guard let self else { return }
            await self.deliver()
            self.delivery = nil
        }
    }

    private func deliver() async {
        guard let server = try? api.backendOrigin else { return }
        // Filter by the original origin: a server change must not send watch
        // activity to a different backend or persist an old access token.
        let records = pending.filter { $0.server == server && !blocked.contains($0.id) }
        var failedQueueIDs = Set(pending.filter { $0.server == server && blocked.contains($0.id) }.map(\.queueID))
        for record in records {
            guard !failedQueueIDs.contains(record.queueID) else { continue }
            var delivered = false
            for delay in [0, 2, 5] {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                do {
                    _ = try await api.reportPlayback(record, expectedServer: server)
                    delivered = true
                    break
                } catch let error as APIError where error.statusCode == 404 {
                    // The backend may have already removed an expired item.
                    delivered = true
                    break
                } catch {
                    lastFailure = error.localizedDescription
                    if !PlaybackDeliveryRetryPolicy.shouldRetry(error) { blocked.insert(record.id); break }
                }
            }
            if delivered {
                pending.removeAll { $0.id == record.id }
                persist()
            } else {
                nextRetry = Date().addingTimeInterval(60)
                // Preserve start-before-finish delivery even after a failure.
                // A bad event must not block unrelated videos from syncing.
                failedQueueIDs.insert(record.queueID)
            }
        }
        if pending.isEmpty {
            warning = nil
            lastFailure = nil
        } else if !pending.contains(where: { $0.server == server }) {
            warning = "Playback activity is waiting for its original Mac connection. Reconnect to that backend to sync automatic removal."
        } else {
            warning = "Automatic removal is waiting for playback activity to reach your Mac. Keep HikaTube open to retry. " + (lastFailure ?? "Check your connection and backend settings.")
        }
    }

    private func persist() {
        // Only origin, queue ID, event, UUID, and observation time are encoded.
        if let data = try? JSONEncoder().encode(pending) { defaults.set(data, forKey: storageKey) }
    }
}
