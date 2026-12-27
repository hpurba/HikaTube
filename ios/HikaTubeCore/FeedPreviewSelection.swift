import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

public enum FeedPreviewMode: String, CaseIterable, Sendable {
    case always, wifi, off

    public var title: String {
        switch self {
        case .always: return "Always on"
        case .wifi: return "Wi-Fi only"
        case .off: return "Off"
        }
    }

    public func allowsPlayback(connected: Bool, wifi: Bool, constrained: Bool) -> Bool {
        guard connected, !constrained else { return false }
        return self == .always || (self == .wifi && wifi)
    }
}

public enum FeedPreviewSelection {
    /// A thumbnail must be mostly visible. Centre distance breaks ties, while
    /// a small margin prevents two adjacent cards from flickering on slow drags.
    public static func candidate(frames: [String: CGRect], viewport: CGRect, current: String? = nil) -> String? {
        guard viewport.size.width > 0, viewport.size.height > 0 else { return nil }
        let candidates = frames.compactMap { id, frame -> (String, CGFloat)? in
            guard frame.size.width > 0, frame.size.height > 0 else { return nil }
            let visible = frame.intersection(viewport)
            guard !visible.isNull, visible.size.width * visible.size.height / (frame.size.width * frame.size.height) >= 0.65 else { return nil }
            return (id, abs(frame.midY - viewport.midY))
        }.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 < $1.1 }
        guard let best = candidates.first else { return nil }
        if let current, let held = candidates.first(where: { $0.0 == current }), held.1 < best.1 + 36 { return current }
        return best.0
    }
}
