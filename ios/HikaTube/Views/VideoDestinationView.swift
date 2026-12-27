import SwiftUI
import HikaTubeCore

/// Compatibility for saved navigation routes: playback itself belongs to root.
struct VideoDestinationView: View {
    let video: Video
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ProgressView().task {
            model.playbackPresentation.open(video: video, model: model)
            dismiss()
        }
    }
}
