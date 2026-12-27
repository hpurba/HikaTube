import SwiftUI
import HikaTubeCore

struct QueueDetailView: View {
    let initial: QueueItem
    let autoplay: Bool
    let expectedOrigin: String?
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var latest: QueueItem?
    @State private var isWorking = false
    @State private var error: String?
    @State private var showOverview = false
    @State private var showInfo = false
    @State private var confirmRemoval = false
    @State private var isRemoving = false
    @State private var queueOrigin: String?

    init(initial: QueueItem, autoplay: Bool = false, expectedOrigin: String? = nil) {
        self.initial = initial
        self.autoplay = autoplay
        self.expectedOrigin = expectedOrigin
    }

    private var item: QueueItem {
        latest ?? (model.queueOrigin == queueOrigin ? model.queue.first { $0.id == initial.id } : nil) ?? initial
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 23) {
                Thumbnail(url: item.thumbnailUrl, duration: item.durationSeconds)
                VStack(alignment: .leading, spacing: 12) {
                    StatusPill(status: item.status)
                    Text(item.title).font(.title2.bold())
                    if let channel = item.channel { Text(channel).font(.subheadline).foregroundStyle(Theme.muted) }
                }
                if item.status == .ready {
                    Button { model.playbackPresentation.open(item: item, model: model) } label: {
                        Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }.buttonStyle(PrimaryButtonStyle())
                } else if item.isActive {
                    VStack(alignment: .leading, spacing: 10) {
                        ProgressView(value: item.boundedProgress).tint(Theme.accent)
                        Text(item.status == .queued ? "Waiting to download…" : "Downloading · \(Int(item.boundedProgress * 100))%")
                            .font(.subheadline).foregroundStyle(Theme.muted)
                        if let downloaded = item.downloadedBytes, downloaded > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: downloaded, countStyle: .file) + " transferred")
                                .font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                        }
                    }
                } else {
                    InlineError(message: item.error ?? "Preparation failed. You can retry or remove this item.")
                    Button("Retry download") { Task { await retry() } }.buttonStyle(PrimaryButtonStyle()).disabled(isWorking)
                }
                if let error { InlineError(message: error) }
                if let date = item.scheduledRemoval {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Scheduled removal", systemImage: "clock.badge.xmark").font(.subheadline.weight(.semibold))
                        Text(date.formatted(date: .abbreviated, time: .shortened)).font(.subheadline)
                    }.padding(15).background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
                }
                Button { showOverview = true } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "sparkles").font(.title2).foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Spoilers").font(.headline).foregroundStyle(.white)
                            Text(overviewStatus).font(.caption).foregroundStyle(Theme.muted)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.muted)
                    }.padding(18).background(Theme.surface, in: RoundedRectangle(cornerRadius: 16))
                }.buttonStyle(.plain)
                Button(role: .destructive) { confirmRemoval = true } label: {
                    HStack {
                        if isRemoving { ProgressView() }
                        else { Label("Delete from Mac", systemImage: "trash") }
                        Spacer()
                    }.font(.subheadline.weight(.semibold)).padding(16)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
                }.disabled(isRemoving)
            }.padding(18)
        }
        .background(Theme.background)
        .navigationTitle("Download details").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showInfo = true } label: { Image(systemName: "info.circle") }
                    .accessibilityLabel("About storage and automatic removal")
            }
        }
        .confirmationDialog("Remove this video?", isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("Delete from Mac", role: .destructive) { Task { await remove() } }
        } message: { Text("This removes the prepared media, transcript, and overview from the Mac mini.") }
        .sheet(isPresented: $showOverview) { OverviewView(queueId: item.id, title: item.title) }
        .sheet(isPresented: $showInfo) { QueueInfoView() }
        .task {
            if queueOrigin == nil { queueOrigin = expectedOrigin ?? (try? model.api.backendOrigin) }
            guard queueOrigin != nil, (try? model.api.backendOrigin) == queueOrigin else {
                error = "Reconnect to the original Mac to view this download."
                return
            }
            model.requestOverview(for: initial.id)
            while !Task.isCancelled {
                do {
                    guard (try? model.api.backendOrigin) == queueOrigin else {
                        error = "Reconnect to the original Mac to view this download."
                        return
                    }
                    let refreshed = try await model.api.queueItem(initial.id)
                    guard !Task.isCancelled, (try? model.api.backendOrigin) == queueOrigin else { return }
                    latest = refreshed
                    await model.refreshOverview(initial.id)
                    error = nil
                }
                catch is CancellationError { return }
                catch { self.error = error.localizedDescription }
                do { try await Task.sleep(for: .seconds(item.isActive ? 3 : 15)) } catch { return }
            }
        }
    }

    private var overviewStatus: String {
        if model.overviewError(for: item.id) != nil { return "Needs attention" }
        if model.isRequestingOverview(for: item.id) { return "Preparing overview…" }
        let status = model.overview(for: item.id)?.status ?? item.overviewStatus
        if status == "ready" { return "AI overview · ready to read" }
        if status == "queued" || status == "generating" {
            return item.isActive ? "Available after download" : "Preparing overview…"
        }
        if status == "failed" || status == "unavailable" { return "Overview unavailable" }
        return "AI overview"
    }

    @MainActor private func retry() async {
        isWorking = true
        defer { isWorking = false }
        do {
            guard (try? model.api.backendOrigin) == queueOrigin else {
                throw APIError(message: "Reconnect to the original Mac to retry this download.", statusCode: 409)
            }
            try await model.api.retry(item.id)
            guard !Task.isCancelled, (try? model.api.backendOrigin) == queueOrigin else { return }
            let refreshed = try await model.api.queueItem(item.id)
            guard !Task.isCancelled, (try? model.api.backendOrigin) == queueOrigin else { return }
            latest = refreshed
            model.requestOverview(for: item.id, retry: true)
            await model.refreshQueue()
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    @MainActor private func remove() async {
        guard !isRemoving else { return }
        isRemoving = true
        defer { isRemoving = false }
        do {
            guard let origin = queueOrigin else {
                throw APIError(message: "Reconnect to the original Mac mini before deleting this video.", statusCode: 409)
            }
            try await model.removeQueueItem(item.id, expectedOrigin: origin)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
