import Foundation

/// A playback session follows the visible downloaded order without wrapping or
/// inserting newly finished downloads ahead of the video already playing.
public struct PlaybackQueue: Sendable {
    public let ids: [String]
    public private(set) var position: Int

    public init(currentID: String, downloadedIDs: [String]) {
        var seen = Set<String>()
        var ordered = downloadedIDs.filter { seen.insert($0).inserted }
        if !seen.contains(currentID) { ordered.insert(currentID, at: 0) }
        ids = ordered
        position = ordered.firstIndex(of: currentID) ?? 0
    }

    public var nextID: String? {
        position + 1 < ids.count ? ids[position + 1] : nil
    }

    public var remainingCount: Int { max(0, ids.count - position - 1) }

    /// Also used to skip a next item that the server has since removed.
    @discardableResult public mutating func advance() -> String? {
        guard let nextID else { return nil }
        position += 1
        return nextID
    }
}
