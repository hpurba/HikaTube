import Foundation

public enum PlaybackOptions {
    public static let speeds: [Double] = (2...20).map { Double($0) / 4 }

    public static func label(_ speed: Double) -> String {
        String(format: "%g×", speed)
    }

    public static func clampedSeek(_ requested: Double, duration: Double) -> Double {
        guard requested.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return min(duration, max(0, requested))
    }
}
