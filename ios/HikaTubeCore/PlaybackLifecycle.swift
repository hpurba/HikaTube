import Foundation

public enum PlaybackEvent: String, Codable, Sendable {
    case started, finished
}

/// Observes playback rather than the intent to play. Seeks and buffering never
/// start a retention clock, and a finish still requires AVPlayer's end event.
public struct PlaybackLifecycle: Sendable {
    private struct Sample: Sendable {
        let position: Double
        let time: Double
        let rate: Double
        let playing: Bool
    }
    private var previous: Sample?
    private var lastConfirmedProgress: Sample?
    private var finishArmed = false
    public private(set) var hasStarted = false
    public private(set) var hasFinished = false

    public init() {}

    public mutating func observe(position: Double, monotonicTime: Double, rate: Double, playing: Bool) -> PlaybackEvent? {
        guard position.isFinite, monotonicTime.isFinite, rate.isFinite else { return nil }
        let sample = Sample(position: position, time: monotonicTime, rate: rate, playing: playing)
        defer { previous = sample }
        guard let previous, playing, previous.playing else { return nil }
        let elapsed = monotonicTime - previous.time
        let advanced = position - previous.position
        // A discontinuity may arrive before its AVPlayer notification. Reject it
        // here too; the next two ordinary samples can establish playback again.
        guard elapsed > 0, elapsed <= 3, advanced > 0.02,
              advanced <= elapsed * max(1, abs(rate), abs(previous.rate)) + 0.5 else {
            if advanced < 0 || advanced > 0.5 {
                finishArmed = false
                lastConfirmedProgress = nil
            }
            return nil
        }
        finishArmed = true
        lastConfirmedProgress = sample
        guard !hasStarted else { return nil }
        hasStarted = true
        return .started
    }

    public mutating func timeJumped() {
        previous = nil
        lastConfirmedProgress = nil
        finishArmed = false
    }

    /// AVPlayer can align its clock to the exact endpoint immediately before
    /// its natural-end notification. Preserve confirmed progress only when
    /// this endpoint alignment still fits the observed playback timeline.
    /// Explicit app seeks continue to use the unconditional method above.
    @discardableResult public mutating func timeJumped(position: Double, duration: Double,
                                                       monotonicTime: Double, rate: Double) -> Bool {
        if hasStarted, !hasFinished, finishArmed,
           position.isFinite, duration.isFinite, duration > 0,
           monotonicTime.isFinite, rate.isFinite,
           abs(position - duration) <= 0.05,
           let progress = lastConfirmedProgress {
            let elapsed = monotonicTime - progress.time
            let advanced = position - progress.position
            let maximumAdvance = elapsed * max(1, abs(rate), abs(progress.rate)) + 0.05
            if elapsed >= 0, elapsed <= 3, advanced >= 0, advanced <= maximumAdvance {
                return true
            }
        }
        timeJumped()
        return false
    }

    public mutating func reachedEnd(position: Double, duration: Double) -> PlaybackEvent? {
        guard hasStarted, !hasFinished, finishArmed,
              position.isFinite, duration.isFinite, duration > 0,
              position >= duration - 0.5 else { return nil }
        hasFinished = true
        return .finished
    }
}

/// Only queue identifiers, clean backend origins, and events are persisted.
/// Credentials and signed media URLs have no place in the durable outbox.
public struct PendingPlaybackEvent: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let server: String
    public let queueID: String
    public let event: PlaybackEvent
    public let occurredAt: Date

    public var occurredAtISO8601: String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: occurredAt)
    }

    public init(server: String, queueID: String, event: PlaybackEvent, occurredAt: Date = Date()) throws {
        self.id = UUID()
        self.server = try URLValidation.backend(server).absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.queueID = queueID
        self.event = event
        self.occurredAt = occurredAt
    }
}
