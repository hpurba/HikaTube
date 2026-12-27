import Combine
import CoreGraphics

/// A command channel that remains live while UIKit covers the SwiftUI watch
/// view. The retained native host consumes `requested` directly.
@MainActor
final class PlayerFullscreenState: ObservableObject {
    @Published var manualFullscreen = false {
        didSet { intentRevision &+= 1; updateRequest() }
    }
    @Published var suppressLandscapeFullscreen = false {
        didSet { intentRevision &+= 1; updateRequest() }
    }
    @Published private(set) var requested = false
    private(set) var landscape = false
    private(set) var minimized = false
    private(set) var intentRevision: UInt64 = 0
    private var updatingLayout = false

    func updateLayout(landscape: Bool, minimized: Bool) {
        let returnedToPortrait = self.landscape && !landscape
        self.landscape = landscape
        self.minimized = minimized
        updatingLayout = true
        if (returnedToPortrait || minimized) && manualFullscreen {
            manualFullscreen = false
        }
        if returnedToPortrait && suppressLandscapeFullscreen {
            suppressLandscapeFullscreen = false
        }
        updatingLayout = false
        updateRequest()
    }

    /// Accept the native fullscreen window size, never the inline video's
    /// aspect-ratio frame. Portrait manual expansion remains valid until an
    /// actual landscape-to-portrait transition occurs.
    func updatePresentedSize(_ size: CGSize) {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return }
        updateLayout(landscape: size.width > size.height, minimized: minimized)
    }

    private func updateRequest() {
        guard !updatingLayout else { return }
        let next = !minimized && (manualFullscreen || (landscape && !suppressLandscapeFullscreen))
        if requested != next { requested = next }
    }
}
