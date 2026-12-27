import SwiftUI
import GoogleSignInSwift
import HikaTubeCore

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var account: GoogleAccount
    @EnvironmentObject private var playbackReports: PlaybackReporter
    @Environment(\.dismiss) private var dismiss
    @State private var server = ""
    @State private var token = ""
    @State private var error: String?
    @State private var saved = false
    @State private var confirmDisconnect = false
    @AppStorage("feedPreviewMode") private var feedPreviewMode = "wifi"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Brand()
                        Spacer()
                        Text("Build " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")).font(.caption.monospaced()).foregroundStyle(Theme.muted)
                    }.padding(.vertical, 12)
                }
                Section {
                    TextField("Backend URL", text: $server)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("Backend server URL")
                    SecureField("Backend access token", text: $token)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .privacySensitive()
                    Button("Save and test connection") { save() }.disabled(model.isConnecting)
                    if model.isConnecting { ProgressView("Connecting to your Mac mini…") }
                    else if saved || model.configuration != nil || model.connectionMessage != nil {
                        if let message = model.connectionMessage {
                            InlineError(message: message)
                        } else if let configuration = model.configuration {
                            Label("Connected · backend \(configuration.version)", systemImage: "checkmark.circle.fill")
                                .font(.subheadline).foregroundStyle(Theme.mint)
                        }
                    }
                    if let error { InlineError(message: error) }
                } header: { Text("Your Mac mini") } footer: {
                    Text("The access token is stored in this device’s Keychain. Use your Mac’s configured HTTPS backend address. The simulator can use 127.0.0.1; your iPhone cannot.")
                }
                if server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http:") {
                    Section {
                        Label("Local HTTP sends credentials without transport encryption. Use only a trusted private network; HTTPS is recommended, especially for YouTube account access.", systemImage: "lock.open")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                Section {
                    if account.isSignedIn {
                        Label(account.name ?? "YouTube account connected", systemImage: "person.crop.circle.fill")
                        Button("Sign out") { account.signOut() }
                        Button("Disconnect Google account", role: .destructive) { confirmDisconnect = true }
                    } else {
                        GoogleSignInButton { Task { await account.signIn() } }
                            .disabled(account.isBusy || !model.isConnected || !account.isConfigured)
                            .padding(.vertical, 5)
                        if !model.isConnected {
                            Text("Save and successfully test your backend connection before linking YouTube.").font(.caption).foregroundStyle(Theme.muted)
                        }
                    }
                    if account.isBusy { ProgressView("Opening Google…") }
                    if let error = account.error { InlineError(message: error) }
                    if !account.isConfigured {
                        Text("Google sign-in needs your iOS OAuth client configuration before building. Queue and local playback work without a Google account.")
                            .font(.caption).foregroundStyle(Theme.muted)
                    }
                } header: { Text("YouTube account") } footer: {
                    Text("Google handles authorization. The app requests read access first and asks for library write permission when you save a video or change subscriptions. Short-lived access tokens pass through your configured backend to YouTube; your Google password never enters HikaTube.")
                }
                Section {
                    Picker("Playback in feeds", selection: $feedPreviewMode) {
                        ForEach(FeedPreviewMode.allCases, id: \.rawValue) { mode in Text(mode.title).tag(mode.rawValue) }
                    }
                    .onChange(of: feedPreviewMode) { _, _ in FeedPreviewPlayback.shared.stop() }
                } header: { Text("Playback") } footer: {
                    Text("Muted previews play as you browse. They pause in Low Power Mode, Low Data Mode, and with Reduce Motion, and never add videos to your queue or start removal timers.")
                }
                if let configuration = model.configuration {
                    Section {
                        capability("Video preparation", enabled: configuration.capabilities.downloads)
                        capability("AI overviews", enabled: configuration.capabilities.overviews)
                        capability("Transcript provider", enabled: configuration.capabilities.transcriptProvider)
                        capability("Manual transcripts", enabled: configuration.capabilities.manualTranscripts)
                        ForEach(configuration.notices ?? [], id: \.self) { notice in
                            Text(notice).font(.caption).foregroundStyle(Theme.muted)
                        }
                    } header: { Text("Backend capabilities") }
                }
                Section {
                    DisclosureGroup("Automatic removal") {
                    Text("Your Mac automatically removes a queued video one hour after playback finishes or two days after its first playback, whichever comes first. Replaying does not extend the deadline. Unplayed videos stay in the queue.")
                    Text("Playback must actually advance to count as started. Finishing is detected when the native player reaches the end. Your Mac runs cleanup after activity is synced, even while this app is closed. If the Mac is unreachable, activity is saved on this device; reopen HikaTube and reconnect to sync it.")
                    }
                    if let warning = playbackReports.warning {
                        InlineError(message: warning)
                        Button("Retry playback activity sync") { playbackReports.retryPending(force: true) }
                    }
                    DisclosureGroup("Playback") {
                    Text("AirPlay sends supported local streams to compatible Apple TV and AirPlay devices. Chromecast is not integrated.")
                    Text("Playback speed offers 0.5×–5× in 0.25× steps. Higher rates depend on the media and device. The player shows the actual rate and availability.")
                    }
                    DisclosureGroup("Privacy and AI overviews") {
                    Text("The configured transcript provider may receive caption text or audio. OpenAI receives transcript text for overviews. Provider credentials stay on your Mac mini. Removing a queued video deletes its media, transcript, and overview on the backend.")
                    }
                    DisclosureGroup("YouTube feeds and library") {
                        Text("For you is recommended by HikaTube from recent playback in your Mac’s shared HikaTube library and your current YouTube subscriptions. It is not YouTube’s personal Home feed and does not use YouTube watch history. You can start with viewing activity without signing in. Popular stays separate. Subscriptions tries the official recent-uploads feed when TV is unavailable. Source details are in each feed’s info panel.")
                        Text("YouTube history and Watch Later remain in YouTube. Playlist changes may request additional Google permission.")
                    }
                    DisclosureGroup("iPhone downloads") {
                        Text("Save a ready video to watch without a connection. Keep HikaTube open until the save finishes. Downloads can use cellular data. Removing a phone copy keeps the Mac copy, and saving never extends a video’s removal deadline.")
                    }
                } header: { Text("Help and privacy") }
            }
            .scrollContentBackground(.hidden).background(Theme.background)
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { server = settings.server; token = BackendCredential.read() }
            .onDisappear { token = "" }
            .confirmationDialog("Disconnect your Google account?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button("Revoke access and disconnect", role: .destructive) { Task { await account.disconnect() } }
            } message: { Text("This revokes HikaTube’s Google authorization. Prepared local media remains in your queue.") }
        }
    }

    private func capability(_ title: String, enabled: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(enabled ? "Available" : "Not configured")
                .font(.caption).foregroundStyle(enabled ? Theme.mint : Theme.muted)
        }
    }
    private func save() {
        do { try settings.save(server: server, token: token); error = nil; saved = true }
        catch { self.error = error.localizedDescription }
    }
}
