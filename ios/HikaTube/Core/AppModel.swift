import SwiftUI
import Combine
import UIKit
import HikaTubeCore

@MainActor final class AppModel: ObservableObject {
    let settings: SettingsStore
    let account = GoogleAccount()
    let offline: OfflineLibrary
    let playbackPresentation = PlaybackPresentation()
    private let playbackDefaults: UserDefaults
    private var offlineChanges: AnyCancellable?
    private var playbackChanges: AnyCancellable?
    private var warmTask: Task<Void, Never>?
    private var warmedScope: String?

    init(settings: SettingsStore? = nil, offline: OfflineLibrary? = nil, playbackDefaults: UserDefaults = .standard) {
        self.settings = settings ?? SettingsStore()
        self.offline = offline ?? OfflineLibrary()
        self.playbackDefaults = playbackDefaults
        offlineChanges = self.offline.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        playbackChanges = playbackPresentation.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        self.offline.setPreparationHandler { [weak self] transfer in
            await self?.prepareSaveToIPhone(transfer)
        }
    }
    lazy var api = APIClient(settings: settings, account: account)
    lazy var playbackReports = PlaybackReporter(api: api, settings: settings, defaults: playbackDefaults)

    @Published private(set) var configuration: BackendConfig?
    @Published private(set) var connectionMessage: String?
    @Published private(set) var isConnecting = false
    @Published private var connectedRevision: UUID?
    @Published private(set) var queue: [QueueItem] = []
    @Published private(set) var queueOrigin: String?
    @Published private(set) var queueError: String?
    @Published var showSettings = false
    @Published var showAddQueue = false
    @Published private(set) var suggestedDownloadURL = ""
    @Published private(set) var isAddingDownload = false
    @Published var downloadNotice: String?
    @Published private var overviewValues: [String: Overview] = [:]
    @Published private var overviewFailures: [String: String] = [:]
    @Published private var overviewBusy = Set<String>()
    private var overviewRequested = Set<String>()
    private var overviewRequests: [String: Task<Void, Never>] = [:]
    private var removedQueueKeys = Set<String>()
    private var queueRevision = UUID()
    private var queueReorderRequest: UUID?
    private var queueRefreshID: UUID?

    var readyCount: Int { queue.filter { $0.status == .ready }.count }
    var activeCount: Int { queue.filter(\.isActive).count }
    var isConnected: Bool { configuration != nil && connectedRevision == settings.revision && !isConnecting }

    func saveToIPhone(_ item: QueueItem, expectedOrigin: String, metadata: Video? = nil) async {
        _ = offline.prepare(item: item, origin: expectedOrigin, metadata: metadata)
    }

    private func prepareSaveToIPhone(_ transfer: OfflineTransfer) async {
        let item = transfer.item
        let expectedOrigin = transfer.origin
        let attempt = transfer.attemptID
        let revision = settings.revision
        func requireCurrentAttempt() throws {
            guard !Task.isCancelled, settings.revision == revision,
                  (try? api.backendOrigin) == expectedOrigin,
                  offline.isPreparing(origin: expectedOrigin, queueID: item.id, attempt: attempt) else {
                throw CancellationError()
            }
        }
        do {
            guard try api.backendOrigin == expectedOrigin else { throw APIError(message: "Reconnect to the original Mac mini to save this video to iPhone.", statusCode: 409) }
            try requireCurrentAttempt()
            // Saving is an explicit transfer: refresh known server retention clocks
            // before persisting a copy, independently of the watch page's snapshot.
            let current = try await api.queueItem(item.id)
            try requireCurrentAttempt()
            guard current.status == .ready else { throw OfflineStorageError.notReady }
            offline.reconcile([current], origin: expectedOrigin)
            for event in playbackReports.pending where event.server == expectedOrigin && event.queueID == item.id {
                offline.record(queueID: item.id, event: event.event, origin: expectedOrigin, at: event.occurredAt)
            }
            try requireCurrentAttempt()
            let url = try await api.streamURL(item.id, fresh: true)
            try requireCurrentAttempt()
            try offline.start(item: current, origin: expectedOrigin, metadata: transfer.metadata,
                              overview: overviewValues[overviewKey(item.id, origin: expectedOrigin)]?.summary ?? item.overview, url: url, attempt: attempt)
        } catch {
            offline.failPreparation(origin: expectedOrigin, queueID: item.id, attempt: attempt, message: error is CancellationError ? "Saving interrupted. Retry on the original Mac connection." : error.localizedDescription)
        }
    }

    func recordPlayback(queueID: String, event: PlaybackEvent, origin: String) {
        offline.record(queueID: queueID, event: event, origin: origin)
        playbackReports.record(queueID: queueID, event: event, server: origin)
    }

    func beginDownload(source: String = "") {
        guard !isAddingDownload else { return }
        let candidate = source.isEmpty ? (UIPasteboard.general.string ?? "") : source
        suggestedDownloadURL = candidate
        guard let url = try? URLValidation.media(candidate) else {
            showAddQueue = true
            return
        }
        Task { await addDownloadWithoutPlaying(url.absoluteString) }
    }

    func addDownloadWithoutPlaying(_ source: String) async {
        guard !isAddingDownload else { return }
        isAddingDownload = true
        downloadNotice = "Adding video…"
        defer { isAddingDownload = false }
        do {
            let url = try URLValidation.media(source)
            _ = try await startDownload(url.absoluteString)
            downloadNotice = "Added to queue · Download starting on your Mac"
        } catch {
            downloadNotice = error.localizedDescription
        }
    }

    func startDownload(_ source: String) async throws -> QueueItem {
        let origin = try api.backendOrigin
        let item = try await api.enqueue(source)
        guard !Task.isCancelled, (try? api.backendOrigin) == origin else {
            throw APIError(message: "The backend connection changed while starting this download. Reopen the video on the intended Mac mini.", statusCode: 409)
        }
        if queueOrigin != origin { queue = [] }
        queueRevision = UUID()
        queueOrigin = origin
        queue.removeAll { $0.id == item.id }
        queue.insert(item, at: 0)
        queueError = nil
        return item
    }

    func removeQueueItem(_ id: String, expectedOrigin: String? = nil) async throws {
        let origin = try api.backendOrigin
        guard expectedOrigin == nil || expectedOrigin == origin else {
            throw APIError(message: "Reconnect to the original Mac mini before deleting this video.", statusCode: 409)
        }
        try await api.remove(id)
        // Queue deletion can happen while this item is in the mini-player or
        // PiP. AVPlayer may retain buffered bytes after the file is removed.
        if let watch = playbackPresentation.watch, watch.item?.id == id, watch.origin == origin {
            playbackPresentation.close()
        }
        removedQueueKeys.insert(overviewKey(id, origin: origin))
        guard (try? api.backendOrigin) == origin else { return }
        queueRevision = UUID()
        queue.removeAll { $0.id == id }
        queueError = nil
        let key = overviewKey(id, origin: origin)
        overviewRequests[key]?.cancel()
        overviewRequests.removeValue(forKey: key)
        overviewRequested.remove(key)
        overviewValues.removeValue(forKey: key)
        overviewFailures.removeValue(forKey: key)
        overviewBusy.remove(key)
    }

    func reorderQueue(_ orderedIDs: [String], expectedOrigin: String) async throws {
        guard queueOrigin == expectedOrigin, try api.backendOrigin == expectedOrigin else {
            throw APIError(message: "Reconnect to the original Mac mini before reordering this queue.", statusCode: 409)
        }
        let oldQueue = queue
        let byID = Dictionary(uniqueKeysWithValues: oldQueue.map { ($0.id, $0) })
        guard orderedIDs.count == oldQueue.count, Set(orderedIDs) == Set(byID.keys) else { return }
        guard queueReorderRequest == nil else {
            throw APIError(message: "Wait for the current move to finish, then try again.", statusCode: 409)
        }
        let revision = UUID()
        queueRevision = revision
        queueReorderRequest = revision
        defer {
            if queueReorderRequest == revision {
                queueReorderRequest = nil
                // Also discard polls started while the order request was pending.
                queueRevision = UUID()
            }
        }
        queue = orderedIDs.compactMap { byID[$0] }
        do {
            let returned = try await api.reorderQueue(orderedIDs, expectedOrigin: expectedOrigin)
            guard !Task.isCancelled, queueOrigin == expectedOrigin, (try? api.backendOrigin) == expectedOrigin,
                  queueReorderRequest == revision else { return }
            if queueRevision == revision, returned.map(\.id) == orderedIDs { queue = returned }
        } catch {
            guard queueOrigin == expectedOrigin, (try? api.backendOrigin) == expectedOrigin,
                  queueReorderRequest == revision else { return }
            if queueRevision == revision { queue = oldQueue }
            queueReorderRequest = nil
            queueRevision = UUID()
            await refreshQueue()
            throw error
        }
    }

    func overview(for id: String) -> Overview? { overviewValues[overviewKey(id)] }
    func overviewError(for id: String) -> String? { overviewFailures[overviewKey(id)] }
    func isRequestingOverview(for id: String) -> Bool { overviewBusy.contains(overviewKey(id)) }

    /// Called only by an explicit video/detail/overview open, never catalog rendering.
    /// The backend persists intent while media downloads and deduplicates provider work.
    func requestOverview(for id: String, retry: Bool = false) {
        let key = overviewKey(id)
        guard overviewRequests[key] == nil else { return }
        if !retry && overviewRequested.contains(key) { return }
        guard let origin = try? api.backendOrigin else {
            overviewFailures[key] = "Connect your Mac mini in Settings to prepare a transcript and overview."
            return
        }
        overviewRequested.insert(key)
        overviewBusy.insert(key)
        overviewFailures.removeValue(forKey: key)
        if retry { overviewValues.removeValue(forKey: key) }
        overviewRequests[key] = Task { [weak self] in
            guard let self else { return }
            defer {
                self.overviewBusy.remove(key)
                self.overviewRequests.removeValue(forKey: key)
            }
            do {
                guard !Task.isCancelled, (try? self.api.backendOrigin) == origin else {
                    self.overviewRequested.remove(key)
                    return
                }
                let result = try await self.api.overview(id, generate: true)
                guard !Task.isCancelled else { return }
                self.overviewValues[self.overviewKey(id, origin: origin)] = result
                self.offline.updateOverview(queueID: id, origin: origin, summary: result.summary)
                self.overviewFailures.removeValue(forKey: key)
            } catch {
                if !Task.isCancelled { self.overviewFailures[key] = error.localizedDescription }
            }
        }
    }

    func refreshOverview(_ id: String) async {
        guard let origin = try? api.backendOrigin else { return }
        let key = overviewKey(id, origin: origin)
        guard !overviewBusy.contains(key) else { return }
        do {
            let result = try await api.overview(id)
            guard !Task.isCancelled, (try? api.backendOrigin) == origin else { return }
            overviewValues[key] = result
            offline.updateOverview(queueID: id, origin: origin, summary: result.summary)
            overviewFailures.removeValue(forKey: key)
        } catch {
            if !Task.isCancelled { overviewFailures[key] = error.localizedDescription }
        }
    }

    private func overviewKey(_ id: String, origin: String? = nil) -> String {
        (origin ?? (try? api.backendOrigin) ?? settings.server) + "|" + id
    }

    func connect() async {
        offline.purgeExpired()
        let revision = settings.revision
        scopeQueue(to: try? api.backendOrigin)
        playbackReports.retryPending(force: true)
        isConnecting = true
        configuration = nil
        connectionMessage = nil
        defer { if revision == settings.revision { isConnecting = false } }
        do {
            try await api.checkHealth()
            let configuration = try await api.config()
            guard revision == settings.revision, !Task.isCancelled else { return }
            self.configuration = configuration
            connectedRevision = revision
            connectionMessage = nil
            await refreshQueue()
        } catch is CancellationError { }
        catch {
            guard revision == settings.revision, !Task.isCancelled else { return }
            configuration = nil
            connectedRevision = nil
            connectionMessage = error.localizedDescription
        }
    }

    func refreshQueue() async {
        let origin = try? api.backendOrigin
        let settingsRevision = settings.revision
        scopeQueue(to: origin)
        let revision = queueRevision
        let requestID = UUID()
        queueRefreshID = requestID
        do {
            let items = try await api.queue()
            guard !Task.isCancelled, (try? api.backendOrigin) == origin,
                  settings.revision == settingsRevision,
                  queueRefreshID == requestID, queueRevision == revision, queueReorderRequest == nil else { return }
            // An older in-flight poll must not bring back a successfully deleted row.
            let updated = items.filter { !removedQueueKeys.contains(overviewKey($0.id, origin: origin)) }
            if queue != updated { queue = updated }
            if queueError != nil { queueError = nil }
            if let origin { offline.reconcile(queue, origin: origin); warmReadyStreams(origin: origin) }
        } catch is CancellationError { }
        catch {
            if !Task.isCancelled, (try? api.backendOrigin) == origin,
               settings.revision == settingsRevision,
               queueRefreshID == requestID, queueRevision == revision, queueReorderRequest == nil,
               queueError != error.localizedDescription { queueError = error.localizedDescription }
        }
    }

    private func warmReadyStreams(origin: String) {
        let ids = Array(queue.filter { $0.status == .ready && offline.entry(origin: origin, queueID: $0.id) == nil }.prefix(2).map(\.id))
        let scope = origin + "|" + settings.revision.uuidString + "|" + ids.joined(separator: ",")
        if warmedScope != scope { warmTask?.cancel(); warmTask = nil }
        guard warmTask == nil else { return }
        warmedScope = scope
        let revision = settings.revision
        warmTask = Task {
            defer { if warmedScope == scope { warmTask = nil } }
            for id in ids {
                guard !Task.isCancelled, settings.revision == revision, (try? api.backendOrigin) == origin else { return }
                await api.warmStreamURL(id)
            }
        }
    }

    private func scopeQueue(to origin: String?) {
        if queueOrigin != origin {
            queueRevision = UUID()
            queueReorderRequest = nil
            warmTask?.cancel()
            warmedScope = nil
            queue = []
            queueError = nil
            queueOrigin = origin
        }
    }

    func pollQueue() async {
        while !Task.isCancelled {
            offline.purgeExpired()
            playbackReports.retryPending()
            await refreshQueue()
            do { try await Task.sleep(for: .seconds(activeCount > 0 ? 3 : 10)) }
            catch { return }
        }
    }
}
