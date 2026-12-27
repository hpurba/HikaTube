import SwiftUI
import HikaTubeCore

struct OverviewView: View {
    let queueId: String
    let title: String
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var isSavingTranscript = false
    @State private var transcriptError: String?
    @State private var transcript = ""
    @State private var showTranscript = false

    private var overview: Overview? { model.overview(for: queueId) }
    private var requestError: String? { model.overviewError(for: queueId) }
    private var isRequesting: Bool { model.isRequestingOverview(for: queueId) }
    private var isWaitingForMedia: Bool { model.queue.first { $0.id == queueId }?.isActive == true }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 23) {
                    SectionHeading(eyebrow: "SPOILERS AHEAD", title: "The whole story")
                    Text(title).font(.headline).foregroundStyle(Theme.muted)
                    Label("This overview reveals outcomes, endings, and key details.", systemImage: "eye")
                        .font(.subheadline).foregroundStyle(.orange)
                        .padding(16).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                    if let summary = overview?.summary, !summary.isEmpty {
                        Text(summary).font(.body).lineSpacing(6).textSelection(.enabled)
                        Text("AI generated from a transcript. It can miss context or make mistakes.")
                            .font(.caption).foregroundStyle(Theme.muted)
                    } else if isRequesting || overview?.isProcessing == true || (overview == nil && requestError == nil) {
                        ProgressView(isWaitingForMedia ? "Waiting for the video download…" : "Creating transcript and spoiler overview…")
                            .frame(maxWidth: .infinity).padding(35)
                        Text(isWaitingForMedia ? "Preparation starts automatically once your Mac mini finishes downloading the video." : "You can close this screen. Preparation continues on your Mac mini.")
                            .font(.caption).foregroundStyle(Theme.muted)
                    } else {
                        Text("Your overview needs attention.").font(.title3.weight(.semibold))
                        InlineError(message: requestError ?? overview?.error ?? "The transcript or overview service isn’t available. Check your Mac mini’s configuration, then retry.")
                        Button {
                            model.requestOverview(for: queueId, retry: true)
                        } label: {
                            Label("Retry transcript and overview", systemImage: "arrow.clockwise")
                        }.buttonStyle(PrimaryButtonStyle()).disabled(isRequesting)
                    }
                    Text("Opening a video automatically prepares its transcript and overview. Depending on your Mac mini’s configuration, the transcript provider processes captions or audio; OpenAI processes the resulting text.")
                        .font(.caption).foregroundStyle(Theme.muted).lineSpacing(3)
                    if let transcriptError { InlineError(message: transcriptError) }
                    Divider().overlay(Theme.surface)
                    DisclosureGroup("Have your own transcript?", isExpanded: $showTranscript) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Paste a transcript you have permission to use. It is stored privately with this video and sent to OpenAI automatically to prepare the overview.")
                                .font(.caption).foregroundStyle(Theme.muted)
                            TextEditor(text: $transcript)
                                .frame(minHeight: 170).scrollContentBackground(.hidden)
                                .padding(10).background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                                .accessibilityLabel("Transcript text")
                            Button(isSavingTranscript ? "Saving transcript…" : "Save transcript and prepare overview") {
                                Task { await saveTranscript() }
                            }
                            .disabled(transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSavingTranscript || isRequesting || overview?.isProcessing == true)
                        }.padding(.top, 12)
                    }.font(.subheadline)
                }.padding(22)
            }
            .background(Theme.background)
            .navigationTitle("AI overview").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                model.requestOverview(for: queueId)
                while !Task.isCancelled {
                    await model.refreshOverview(queueId)
                    do { try await Task.sleep(for: .seconds(overview?.isProcessing == true || isRequesting ? 3 : 10)) }
                    catch { return }
                }
            }
        }
    }

    @MainActor private func saveTranscript() async {
        isSavingTranscript = true
        defer { isSavingTranscript = false }
        do {
            try await model.api.submitTranscript(transcript.trimmingCharacters(in: .whitespacesAndNewlines), for: queueId)
            transcript = ""
            showTranscript = false
            transcriptError = nil
            model.requestOverview(for: queueId, retry: true)
        } catch { transcriptError = error.localizedDescription }
    }
}
