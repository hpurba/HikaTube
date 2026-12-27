import SwiftUI
import GoogleSignIn

@main
struct HikaTubeApp: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["HIKATUBE_QUEUE_MENU_UI_TEST"] == "1" {
                QueueMenuInteractionHarness()
            } else if ProcessInfo.processInfo.environment["HIKATUBE_FULLSCREEN_UI_TEST"] == "1" {
                FullscreenInteractionHarness()
            } else { appContent }
            #else
            appContent
            #endif
        }
    }

    @ViewBuilder private var appContent: some View {
        #if DEBUG
        if ProcessInfo.processInfo.environment["HIKATUBE_PLAYBACK_ACCEPTANCE"] == "1" {
            PlaybackAcceptanceView()
        } else { HikaTubeRoot() }
        #else
        HikaTubeRoot()
        #endif
    }
}

private struct HikaTubeRoot: View {
    @StateObject private var model = AppModel()

    var body: some View {
        RootView()
            .environmentObject(model)
            .environmentObject(model.settings)
            .environmentObject(model.account)
            .environmentObject(model.playbackReports)
            .preferredColorScheme(.dark)
            .tint(.white)
            .onOpenURL { GIDSignIn.sharedInstance.handle($0) }
    }
}
