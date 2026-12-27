import SwiftUI
import UIKit

/// One host stays mounted while its bounds change between watch and mini-player.
struct PlaybackOverlay: View {
    @ObservedObject var presentation: PlaybackPresentation
    var tabBarFrame: CGRect = .zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            if let watch = presentation.watch {
                let minimized = presentation.isMinimized
                let bottom = minimized && !tabBarFrame.isEmpty
                    ? max(0, geometry.frame(in: .global).maxY - tabBarFrame.minY) + 6 : 0
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    NavigationStack {
                        WatchView(watch: watch, presentation: presentation, minimized: minimized,
                                  landscapeOverride: geometry.size.width > geometry.size.height)
                    }
                    .id(ObjectIdentifier(watch))
                    .frame(height: minimized ? 64 : geometry.size.height)
                    .background(Theme.background)
                    .shadow(color: .black.opacity(minimized ? 0.35 : 0), radius: 12, y: -3)
                    .padding(.horizontal, minimized ? 8 : 0)
                    .padding(.bottom, bottom)
                    .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.9), value: minimized)
                }
            }
        }
    }
}

/// Read the actual native tab bar's frame so the mini-player clears both the
/// classic and floating tab bar without guessing a device-specific bottom inset.
struct TabBarFrameReader: UIViewRepresentable {
    var onChange: (CGRect) -> Void

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.onChange = onChange
        probe.isUserInteractionEnabled = false
        return probe
    }
    func updateUIView(_ view: Probe, context: Context) {
        view.onChange = onChange
        view.setNeedsLayout()
    }

    final class Probe: UIView {
        var onChange: ((CGRect) -> Void)?
        private var lastFrame = CGRect.zero
        override func didMoveToWindow() { super.didMoveToWindow(); report() }
        override func layoutSubviews() { super.layoutSubviews(); report() }
        private func report() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window,
                      let tabBar = self.findTabBar(in: window), !tabBar.isHidden else { return }
                let frame = tabBar.convert(tabBar.bounds, to: window)
                guard frame != self.lastFrame else { return }
                self.lastFrame = frame
                self.onChange?(frame)
            }
        }
        private func findTabBar(in view: UIView) -> UITabBar? {
            if let tabBar = view as? UITabBar { return tabBar }
            return view.subviews.lazy.compactMap { self.findTabBar(in: $0) }.first
        }
    }
}
