import SwiftUI
import UIKit
import HikaTubeCore

/// Only changes that alter a command or its target may rebuild an open menu.
private struct QueueMenuRevision: Equatable {
    let itemID: String
    let videoID: String?
    let title: String
    let status: QueueStatus
    let origin: String?
    let settingsRevision: UUID
    let transferID: String?
    let transferAttemptID: UUID?
    let transferPhase: OfflineTransfer.Phase?
    let saved: Bool
    let showsReorder: Bool
    let canReorder: Bool
    let canDelete: Bool
    let isFirst: Bool
    let isLast: Bool
}

private enum QueueMenuCommand: String {
    case save, retry, cancel, details, delete
    case moveUp = "move-up"
    case moveDown = "move-down"
    case moveBottom = "move-bottom"
}

/// Keep the presented UIKit action tree outside SwiftUI's menu reparenting.
/// Parent updates refresh dispatch, but equal revisions never replace the menu.
private struct QueueActionButton: UIViewRepresentable {
    let revision: QueueMenuRevision
    let perform: @MainActor (QueueMenuCommand, QueueMenuRevision) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "ellipsis"), for: .normal)
        button.imageView?.transform = CGAffineTransform(rotationAngle: .pi / 2)
        button.tintColor = .white
        button.showsMenuAsPrimaryAction = true
        button.preferredMenuElementOrder = .fixed
        updateUIView(button, context: context)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.perform = perform
        guard coordinator.revision != revision else { return }
        coordinator.revision = revision
        button.accessibilityIdentifier = "queue-actions-\(revision.itemID)"
        button.accessibilityLabel = "More options for \(revision.title)"
        button.menu = coordinator.menu(for: revision)
    }

    static func dismantleUIView(_ button: UIButton, coordinator: Coordinator) {
        coordinator.perform = nil
        button.menu = nil
    }

    @MainActor final class Coordinator {
        var revision: QueueMenuRevision?
        var perform: (@MainActor (QueueMenuCommand, QueueMenuRevision) -> Void)?

        func menu(for revision: QueueMenuRevision) -> UIMenu {
            func action(_ command: QueueMenuCommand, _ title: String, _ symbol: String,
                        enabled: Bool = true, destructive: Bool = false) -> UIAction {
                let identifier = "queue-menu-\(command.rawValue)-\(revision.itemID)"
                var attributes: UIMenuElement.Attributes = []
                if !enabled { attributes.insert(.disabled) }
                if destructive { attributes.insert(.destructive) }
                let result = UIAction(title: title, image: UIImage(systemName: symbol),
                                      identifier: UIAction.Identifier(identifier), attributes: attributes) { [weak self] _ in
                    // Retain this command's original scope/attempt even when a
                    // parent update supplies a newer dispatcher during display.
                    self?.perform?(command, revision)
                }
                result.accessibilityIdentifier = identifier
                return result
            }

            func status(_ title: String, _ symbol: String) -> UIAction {
                let result = UIAction(title: title, image: UIImage(systemName: symbol),
                                      attributes: .disabled) { _ in }
                result.accessibilityIdentifier = "queue-menu-status-\(revision.itemID)"
                return result
            }

            var children: [UIMenuElement] = []
            if revision.status == .ready, revision.origin != nil {
                if revision.saved {
                    children.append(status("Saved to iPhone", "checkmark.circle.fill"))
                } else if revision.transferPhase == .queued || revision.transferPhase == .preparing
                            || revision.transferPhase == .downloading {
                    children.append(status(revision.transferPhase == .queued ? "Queued for iPhone" : "Saving to iPhone…",
                                           revision.transferPhase == .queued ? "clock" : "arrow.down.to.line"))
                    children.append(action(.cancel, "Cancel save", "xmark.circle", destructive: true))
                } else {
                    children.append(action(revision.transferID == nil ? .save : .retry,
                                           revision.transferID == nil ? "Save to iPhone" : "Retry save to iPhone",
                                           "arrow.down.to.line"))
                }
            }
            children.append(action(.details, "Download details", "info.circle"))
            if revision.showsReorder {
                children.append(UIMenu(title: "Queue order", options: .displayInline, children: [
                    action(.moveUp, "Move up", "arrow.up", enabled: revision.canReorder && !revision.isFirst),
                    action(.moveDown, "Move down", "arrow.down", enabled: revision.canReorder && !revision.isLast),
                    action(.moveBottom, "Move to bottom", "arrow.down.to.line", enabled: revision.canReorder && !revision.isLast)
                ]))
            }
            children.append(UIMenu(options: .displayInline, children: [
                action(.delete, "Delete from Mac", "trash", enabled: revision.canDelete, destructive: true)
            ]))
            return UIMenu(children: children)
        }
    }
}

struct QueueView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var playbackReports: PlaybackReporter
    @State private var filter = "All"
    @State private var pendingDeletion: QueueItem?
    @State private var pendingDeletionOrigin: String?
    @State private var isDeleting = false
    @State private var deletionError: String?
    @State private var reorderError: String?
    @State private var reorderBusy = false
    @State private var previewOrder: [String]?
    @State private var showInfo = false
    @State private var selectedItem: QueueItem?
    @State private var showDetails = false
    @State private var editMode = EditMode.inactive
    private var canReorder: Bool { filter == "All" && model.queueOrigin != nil && !reorderBusy && !isDeleting }
    private var canDelete: Bool { model.queueOrigin != nil && !reorderBusy && !isDeleting }
    private let filters = ["All", "Ready", "Preparing", "Failed"]
    private var orderedQueue: [QueueItem] {
        guard let previewOrder else { return model.queue }
        let byID = Dictionary(uniqueKeysWithValues: model.queue.map { ($0.id, $0) })
        let knownIDs = Set(previewOrder)
        return previewOrder.compactMap { byID[$0] } + model.queue.filter { !knownIDs.contains($0.id) }
    }
    private var filtered: [QueueItem] {
        orderedQueue.filter {
            switch filter {
            case "Ready": return $0.status == .ready
            case "Preparing": return $0.isActive
            case "Failed": return $0.status == .failed
            default: return true
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    queueHeader
                    filterBar
                    if let error = model.queueError { InlineError(message: error) }
                    if let deletionError { InlineError(message: deletionError) }
                    if let reorderError { InlineError(message: reorderError) }
                    if let warning = playbackReports.warning {
                        VStack(alignment: .leading, spacing: 8) {
                            InlineError(message: warning)
                            Button("Retry sync") { playbackReports.retryPending(force: true) }
                                .font(.caption).foregroundStyle(Theme.accent)
                        }
                    }
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Theme.background)
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))

                Section {
                    if filtered.isEmpty {
                        EmptyState(icon: "tray", title: model.queue.isEmpty ? "Your queue is empty" : "No videos",
                                   message: model.queue.isEmpty ? "Add a video to watch it here." : "Try another filter.",
                                   action: model.queue.isEmpty ? "Add video" : nil,
                                   perform: model.queue.isEmpty ? { model.beginDownload() } : nil)
                            .listRowSeparator(.hidden)
                    }
                    ForEach(filtered) { item in
                        queueRow(item)
                            .moveDisabled(!canReorder)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                if canDelete {
                                    // A full swipe commits deletion. Keep the row until
                                    // the Mac confirms success so failures remain recoverable.
                                    Button {
                                        let origin = model.queueOrigin
                                        Task { await remove(item, expectedOrigin: origin) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                    .tint(.red)
                                    .accessibilityLabel("Delete \(item.title) from Mac")
                                }
                            }
                    }
                    .onMove(perform: reorder)
                } header: {
                    HStack(spacing: 6) {
                        Text("On your Mac")
                        Text("· \(filtered.count)").foregroundStyle(Theme.muted)
                        Spacer()
                        if reorderBusy { ProgressView().controlSize(.small).accessibilityLabel("Saving queue order") }
                    }
                    .font(.subheadline.weight(.semibold))
                    .textCase(nil)
                    .foregroundStyle(.white)
                }
                .listRowBackground(Theme.background)
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 8))
                .listRowSeparator(.hidden)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            // Normal list mode permits trailing swipe actions and long-press
            // reordering. Reorder reveals the native handles when wanted.
            .environment(\.editMode, $editMode)
            .onChange(of: filter) { _, _ in editMode = .inactive }
            .onChange(of: model.queueOrigin) { _, _ in editMode = .inactive }
            .onChange(of: model.queue.count) { _, count in
                if count < 2 { editMode = .inactive }
            }
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .modifier(ChannelNavigationDestination(tab: 1))
            .toolbar { AppToolbar() }
            .refreshable { await model.refreshQueue() }
            .navigationDestination(isPresented: $showDetails) {
                if let selectedItem { QueueDetailView(initial: selectedItem, expectedOrigin: model.queueOrigin) }
            }
            .sheet(isPresented: $showInfo) { QueueInfoView() }
            .confirmationDialog("Delete from your Mac?", isPresented: Binding(
                get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
            ), titleVisibility: .visible, presenting: pendingDeletion) { item in
                Button("Delete from Mac", role: .destructive) {
                    let origin = pendingDeletionOrigin
                    Task { await remove(item, expectedOrigin: origin) }
                }
            } message: { item in
                Text("\(item.title), its transcript, and overview will be deleted. Any iPhone copy is kept until its removal time.")
            }
        }
    }

    private var queueHeader: some View {
        HStack(alignment: .center) {
            Text("Queue").font(.title.bold())
            Text("\(model.queue.count)").font(.title3).foregroundStyle(Theme.muted)
            Spacer()
            if filter == "All", model.queue.count > 1 {
                Button(editMode.isEditing ? "Done" : "Reorder") {
                    withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderless)
                .disabled(!canReorder)
                .accessibilityHint(editMode.isEditing ? "Finish reordering the queue" : "Show drag handles")
            }
            Button { showInfo = true } label: { Image(systemName: "info.circle").frame(width: 44, height: 44) }
                .buttonStyle(.plain).foregroundStyle(Theme.muted)
                .accessibilityLabel("About your queue")
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(filters, id: \.self) { item in
                    Button { filter = item } label: {
                        Text(item).font(.subheadline.weight(.semibold))
                            .foregroundStyle(filter == item ? .black : .white)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(filter == item ? Color.white : Theme.surface, in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(filter == item ? .isSelected : [])
                }
            }
        }
    }

    private func queueRow(_ item: QueueItem) -> some View {
        let origin = model.queueOrigin
        let transfer = origin.flatMap { model.offline.transfer(origin: $0, queueID: item.id) }
        let saved = origin.flatMap { model.offline.entry(origin: $0, queueID: item.id) } != nil
        let revision = QueueMenuRevision(
            itemID: item.id, videoID: item.videoId, title: item.title, status: item.status,
            origin: origin, settingsRevision: model.settings.revision,
            transferID: transfer?.id, transferAttemptID: transfer?.attemptID, transferPhase: transfer?.phase,
            saved: saved, showsReorder: filter == "All" && model.queue.count > 1,
            canReorder: canReorder, canDelete: canDelete,
            isFirst: model.queue.first?.id == item.id, isLast: model.queue.last?.id == item.id
        )
        return HStack(spacing: 2) {
            Button {
                model.playbackPresentation.open(item: item, model: model)
            } label: {
                QueueRow(item: item, transfer: transfer, savedToIPhone: saved)
            }
                .buttonStyle(.plain)
                .accessibilityHint("Opens video")
                .accessibilityIdentifier("queue-play-\(item.id)")
            QueueActionButton(revision: revision, perform: performMenuCommand)
                .frame(width: 44, height: 44)
        }
    }

    private func performMenuCommand(_ command: QueueMenuCommand, revision: QueueMenuRevision) {
        guard let origin = revision.origin, let current = currentMenuItem(revision) else { return }
        switch command {
        case .save, .retry:
            Task {
                guard let current = currentMenuItem(revision), current.status == .ready,
                      model.offline.transfer(origin: origin, queueID: current.id)?.attemptID
                        == revision.transferAttemptID else { return }
                await model.saveToIPhone(current, expectedOrigin: origin)
            }
        case .cancel:
            guard let transfer = model.offline.transfer(origin: origin, queueID: revision.itemID),
                  transfer.id == revision.transferID,
                  transfer.attemptID == revision.transferAttemptID, transfer.isActive else { return }
            model.offline.cancel(transfer.id)
        case .details:
            selectedItem = current
            showDetails = true
        case .moveUp:
            guard canReorder else { return }
            move(current, direction: -1)
        case .moveDown:
            guard canReorder else { return }
            move(current, direction: 1)
        case .moveBottom:
            guard canReorder else { return }
            moveToEnd(current)
        case .delete:
            guard canDelete else { return }
            requestDeletion(current)
        }
    }

    private func currentMenuItem(_ revision: QueueMenuRevision) -> QueueItem? {
        guard model.settings.revision == revision.settingsRevision,
              let origin = revision.origin, model.queueOrigin == origin,
              (try? model.api.backendOrigin) == origin,
              let current = model.queue.first(where: { $0.id == revision.itemID }),
              current.videoId == revision.videoID else { return nil }
        return current
    }

    private func requestDeletion(_ item: QueueItem) {
        guard canDelete else { return }
        pendingDeletionOrigin = model.queueOrigin
        pendingDeletion = item
    }

    private func reorder(from source: IndexSet, to destination: Int) {
        guard canReorder else { return }
        var ids = model.queue.map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        persistOrder(ids)
    }

    private func move(_ item: QueueItem, direction: Int) {
        let ids = model.queue.map(\.id)
        persistOrder(direction < 0 ? QueueOrdering.moveUp(item.id, in: ids) : QueueOrdering.moveDown(item.id, in: ids))
    }

    private func moveToEnd(_ item: QueueItem) {
        persistOrder(QueueOrdering.moveToEnd(item.id, in: model.queue.map(\.id)))
    }

    private func persistOrder(_ ids: [String]) {
        guard canReorder, let origin = model.queueOrigin, ids != model.queue.map(\.id) else { return }
        // Apply synchronously so the native drag settles at its new position before
        // the network request begins. The model restores server order on failure.
        previewOrder = ids
        reorderBusy = true
        reorderError = nil
        Task { @MainActor in
            defer { previewOrder = nil; reorderBusy = false }
            do { try await model.reorderQueue(ids, expectedOrigin: origin) }
            catch { reorderError = error.localizedDescription }
        }
    }

    @MainActor private func remove(_ item: QueueItem, expectedOrigin: String?) async {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        do {
            guard let origin = expectedOrigin else {
                throw APIError(message: "Reconnect to your Mac before deleting this video.", statusCode: 409)
            }
            try await model.removeQueueItem(item.id, expectedOrigin: origin)
            deletionError = nil
        } catch { deletionError = error.localizedDescription }
    }
}

struct QueueRow: View {
    let item: QueueItem
    var transfer: OfflineTransfer? = nil
    var savedToIPhone = false
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Thumbnail(url: item.thumbnailUrl, duration: item.durationSeconds, cornerRadius: 8).frame(width: 108)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.subheadline.weight(.medium)).lineLimit(2).foregroundStyle(.white)
                if let channel = item.channel, !channel.isEmpty {
                    Text(channel).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                }
                if item.status == .downloading {
                    ProgressView(value: item.boundedProgress).tint(Theme.accent)
                    Text("Downloading · \(Int(item.boundedProgress * 100))%")
                        .font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted)
                } else if item.status == .ready, savedToIPhone {
                    Label("Saved to iPhone", systemImage: "checkmark.circle.fill")
                        .font(.caption2).foregroundStyle(Theme.muted)
                } else if item.status == .ready, let transfer {
                    phoneSaveStatus(transfer)
                } else {
                    Text(status).font(.caption2).foregroundStyle(item.status == .failed ? .orange : Theme.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private func phoneSaveStatus(_ transfer: OfflineTransfer) -> some View {
        switch transfer.phase {
        case .queued:
            Label("Queued for iPhone", systemImage: "clock")
                .font(.caption2).foregroundStyle(Theme.muted)
        case .preparing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Preparing iPhone download…").font(.caption2).foregroundStyle(Theme.muted)
            }
        case .downloading:
            if transfer.expected > 0 {
                ProgressView(value: transfer.progress).tint(Theme.mint)
                Text("Saving to iPhone · \(Int(transfer.progress * 100))%")
                    .font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted)
            } else {
                Text("Saving to iPhone…").font(.caption2).foregroundStyle(Theme.muted)
            }
        case .failed:
            Text(transfer.error ?? "Couldn’t save to iPhone. Retry from the menu.")
                .font(.caption2).foregroundStyle(.orange).lineLimit(2)
        case .cancelled:
            Text("iPhone save cancelled").font(.caption2).foregroundStyle(Theme.muted)
        }
    }

    private var status: String {
        switch item.status {
        case .ready: return "Ready"
        case .queued: return "Waiting to download"
        case .downloading: return "Downloading"
        case .failed: return "Download failed"
        }
    }
}

struct QueueInfoView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section("Queue") {
                    Text("Videos are prepared and stored on your Mac. Tap a video to watch, or paste a copied link with the clipboard button.")
                    Label("Swipe left on a video to delete it from your Mac.", systemImage: "trash")
                    Label("In All, hold and drag a row to change the playback order. Tap Reorder to show drag handles.", systemImage: "line.3.horizontal")
                    Text("The ••• menu also offers Move up, Move down, and Move to bottom.")
                }
                Section("Downloads") {
                    Text("Choose Save to iPhone from a video’s menu, then open the Downloads tab to see progress and watch saved videos offline. Deleting a Mac video keeps its iPhone copy; removing an iPhone copy keeps the Mac video.")
                }
                Section("Automatic removal") {
                    Text("Unplayed videos stay in your queue. Once playback starts, a video is removed after 48 hours or one hour after finishing, whichever comes first. Replaying does not extend this time.")
                    Text("Deleting a Mac video also removes its transcript and overview.")
                }
            }
            .font(.subheadline)
            .scrollContentBackground(.hidden).background(Theme.background)
            .navigationTitle("Queue info").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

struct AddQueueView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var source = ""
    @State private var isSaving = false
    @State private var error: String?
    @State private var submittedItem: QueueItem?
    @State private var showConnectionSettings = false

    init(initialSource: String = "") {
        _source = State(initialValue: initialSource)
    }

    private var sourceHost: String? {
        URLComponents(string: source.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased()
    }
    private var isYouTubeSource: Bool {
        sourceHost.map { ["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be", "www.youtu.be"].contains($0) } ?? false
    }
    private var allowedHosts: [String] { model.configuration?.downloadSources?.allowedHosts ?? [] }
    private var unavailableReason: String? {
        guard model.isConnected, let configuration = model.configuration else {
            return model.connectionMessage ?? "Connect and test your Mac mini in Settings before starting a download."
        }
        guard configuration.capabilities.downloads else { return "Server downloads aren’t available on your Mac mini yet." }
        if source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        if isYouTubeSource {
            return configuration.capabilities.youtubeDownloads ? nil : "YouTube downloads aren’t enabled on this backend. Use a supported direct video link instead."
        }
        if configuration.capabilities.directDownloads == false {
            return "No supported direct video sources are configured on your Mac mini yet."
        }
        if let host = sourceHost, !allowedHosts.isEmpty, !allowedHosts.contains(where: { $0.lowercased() == host }) {
            return "This video host isn’t supported by your Mac mini. Choose a link from one of the supported sources listed above."
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(model.configuration?.capabilities.youtubeDownloads == true ? "Paste a YouTube video link" : "https://media.example.com/my-video.mp4", text: $source, axis: .vertical)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("Video URL")
                    if !allowedHosts.isEmpty {
                        DisclosureGroup("Supported sources") {
                            Text(allowedHosts.joined(separator: ", "))
                                .font(.caption).foregroundStyle(Theme.muted).textSelection(.enabled)
                        }
                    }
                } header: { Text("Video link") }
                footer: { Text("Your Mac prepares the video for playback in HikaTube.") }
                if let reason = unavailableReason {
                    Section {
                        InlineError(message: reason)
                        if !model.isConnected {
                            Button("Connection settings") { showConnectionSettings = true }
                        }
                    }
                }
                if let error { Section { InlineError(message: error) } }
                Section {
                    Button {
                        Task { await save() }
                    } label: {
                        HStack {
                            Spacer()
                            if isSaving { ProgressView() } else { Label("Add to queue", systemImage: "plus") }
                            Spacer()
                        }.font(.headline)
                    }
                    .disabled(source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving || unavailableReason != nil)
                }
            }
            .scrollContentBackground(.hidden).background(Theme.background)
            .navigationTitle("Add video").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(submittedItem == nil ? "Cancel" : "Done") { dismiss() } } }
            .sheet(isPresented: $showConnectionSettings) { SettingsView() }
        }
    }

    @MainActor private func save() async {
        isSaving = true
        defer { isSaving = false }
        do {
            if let reason = unavailableReason { error = reason; return }
            let url = try URLValidation.media(source)
            submittedItem = try await model.startDownload(url.absoluteString)
            error = nil
            if submittedItem != nil {
                model.downloadNotice = "Added to queue · Download starting on your Mac"
                dismiss()
            }
        } catch { self.error = error.localizedDescription }
    }
}
