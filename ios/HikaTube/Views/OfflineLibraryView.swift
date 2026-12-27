import SwiftUI
import HikaTubeCore

struct OfflineLibraryView: View {
    @EnvironmentObject private var model: AppModel
    @State private var pendingRemoval: OfflineVideo?
    @State private var error: String?
    @State private var showInfo = false

    var body: some View {
        List {
            if let warning = model.offline.storageError { InlineError(message: warning) }
            if let error { InlineError(message: error) }
            if !model.offline.transfers.isEmpty {
                Section("Saving to iPhone") {
                    ForEach(model.offline.transfers) { transfer in
                        OfflineTransferStatus(transfer: transfer)
                    }
                }
                .listRowBackground(Theme.surface)
            }
            Section {
                ForEach(model.offline.availableEntries) { entry in
                    HStack(alignment: .top, spacing: 4) {
                        Button { model.playbackPresentation.open(offline: entry, model: model) } label: {
                            HStack(alignment: .top, spacing: 10) {
                                OfflineThumbnail(entry: entry, library: model.offline)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.title).font(.subheadline.weight(.medium)).lineLimit(2).foregroundStyle(.white)
                                    Text(entry.channel).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                                    Text([ByteCountFormatter.string(fromByteCount: entry.byteCount, countStyle: .file), DisplayFormat.duration(entry.durationSeconds)]
                                        .filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption2).foregroundStyle(Theme.muted)
                                    if let deadline = entry.removalDate {
                                        Text("Removes " + deadline.formatted(date: .abbreviated, time: .shortened))
                                            .font(.caption2).foregroundStyle(Theme.muted)
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        OverflowMenu(title: entry.title, vertical: true, revision: entry) {
                            Button(role: .destructive) { pendingRemoval = entry } label: {
                                Label("Remove from iPhone", systemImage: "trash")
                            }
                        }
                        .accessibilityIdentifier("offline-actions-\(entry.id)")
                    }
                    .padding(.vertical, 4)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button { remove(entry) } label: {
                            Label("Remove", systemImage: "trash")
                        }
                        .tint(.red)
                        .accessibilityLabel("Remove \(entry.title) from iPhone")
                    }
                }
                if model.offline.availableEntries.isEmpty && model.offline.transfers.isEmpty {
                    EmptyState(icon: "arrow.down.circle", title: "No downloads yet", message: "Choose Save to iPhone from a video’s menu to watch it offline.")
                }
            } header: {
                HStack {
                    Text("On this iPhone")
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: model.offline.usedBytes, countStyle: .file))
                }
                .textCase(nil)
            }
            .listRowBackground(Theme.background)
            .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .environment(\.editMode, .constant(.inactive))
        .scrollContentBackground(.hidden).background(Theme.background)
        .navigationTitle("Downloads").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showInfo = true } label: { Image(systemName: "info.circle") }
                    .accessibilityLabel("About offline downloads")
            }
        }
        .sheet(isPresented: $showInfo) { OfflineDownloadInfoView() }
        .confirmationDialog("Remove from this iPhone?", isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        ), titleVisibility: .visible, presenting: pendingRemoval) { entry in
            Button("Remove from iPhone", role: .destructive) { remove(entry) }
        } message: { entry in Text("\(entry.title) will be removed from this iPhone. The Mac copy is kept.") }
    }

    private func remove(_ entry: OfflineVideo) {
        let watch = model.playbackPresentation.watch
        let current = watch?.item?.id == entry.queueID && watch?.origin == entry.origin
            && watch?.isPlayingOffline == true
        do {
            try model.offline.remove(entry)
            error = nil
            if current { model.playbackPresentation.close() }
        } catch {
            self.error = error.localizedDescription
            // A persistence failure may follow successful file removal. Stop
            // that player, but preserve playback if its local file still exists.
            if current, model.offline.entry(id: entry.id) == nil { model.playbackPresentation.close() }
        }
    }
}

private struct OfflineThumbnail: View {
    let entry: OfflineVideo
    let library: OfflineLibrary
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Theme.surface
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 28)).foregroundStyle(Theme.muted)
            }
        }
        .frame(width: 100, height: 62)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .accessibilityHidden(true)
        .task(id: entry.id) {
            image = nil
            let data = await library.thumbnailData(for: entry)
            guard !Task.isCancelled else { return }
            image = data.flatMap { UIImage(data: $0) }
        }
    }
}

private struct OfflineDownloadInfoView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section("Save for offline playback") {
                    Text("Downloads play without your Mac or an internet connection. Keep HikaTube open until saving finishes. Your current network, including cellular, may be used.")
                    Text("Videos save one at a time. Add more to queue them; the next starts automatically. Downloads interrupted by closing the app must be added again. Each video can be up to 8 GB, with at least 512 MB of device storage kept free.")
                }
                Section("Automatic removal") {
                    Text("Unplayed copies stay saved. Once playback starts, a copy expires after 48 hours or one hour after finishing, whichever comes first. An earlier Mac removal deadline also applies.")
                    Text("Expired copies cannot be played. HikaTube deletes them while the app is active or when it reopens; iOS may delay deletion while the app is suspended.")
                }
                Section("Storage") {
                    Text("Swipe left on a saved video to remove it from this iPhone.")
                    Text("Removing an iPhone copy keeps the Mac video. Copies stay in HikaTube’s private storage and are marked for exclusion from device backup.")
                }
            }
            .font(.subheadline)
            .scrollContentBackground(.hidden).background(Theme.background)
            .navigationTitle("Download info").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

struct OfflineTransferStatus: View {
    @EnvironmentObject private var model: AppModel
    let transfer: OfflineTransfer
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(transfer.item.title).font(.caption.weight(.semibold)).lineLimit(2)
            if transfer.isActive {
                if transfer.phase == .queued {
                    Label("Queued · waiting to download", systemImage: "clock")
                        .font(.caption).foregroundStyle(Theme.muted)
                } else if transfer.phase == .preparing { ProgressView("Preparing…").font(.caption) }
                else {
                    if transfer.expected > 0 { ProgressView(value: transfer.progress).tint(Theme.mint) }
                    else { ProgressView().tint(Theme.mint) }
                    Text("Saving to iPhone · " + ByteCountFormatter.string(fromByteCount: transfer.received, countStyle: .file)
                         + (transfer.expected > 0 ? " of " + ByteCountFormatter.string(fromByteCount: transfer.expected, countStyle: .file) : ""))
                        .font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted)
                }
                HStack {
                    Text("Keep HikaTube open. Cellular data may be used.").font(.caption2).foregroundStyle(Theme.muted)
                    Spacer()
                    Button("Cancel") { model.offline.cancel(transfer.id) }
                        .font(.caption.weight(.semibold)).buttonStyle(.borderless)
                }
            } else {
                if let error = transfer.error { InlineError(message: error) }
                Button("Retry download") {
                    Task { await model.saveToIPhone(transfer.item, expectedOrigin: transfer.origin, metadata: transfer.metadata) }
                }.font(.caption.weight(.semibold)).buttonStyle(.borderless)
            }
        }
    }
}
