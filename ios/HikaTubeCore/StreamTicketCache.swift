import Foundation

/// Process-memory-only stream metadata. Signed URLs are never encoded or persisted.
public struct StreamTicketCache: Sendable {
    public struct Key: Hashable, Sendable {
        public let backendOrigin: String
        public let revision: UUID
        public let queueID: String

        public init(backendOrigin: String, revision: UUID, queueID: String) {
            self.backendOrigin = backendOrigin
            self.revision = revision
            self.queueID = queueID
        }
    }

    public struct Ticket: Equatable, Sendable {
        public let url: URL
        public let expiresAt: Date

        public init(url: URL, expiresAt: Date) {
            self.url = url
            self.expiresAt = expiresAt
        }
    }

    private let capacity: Int
    private let safetyMargin: TimeInterval
    private var entries: [Key: Ticket] = [:]
    private var recency: [Key] = []

    public init(capacity: Int = 4, safetyMargin: TimeInterval = 60) {
        self.capacity = min(4, max(0, capacity))
        self.safetyMargin = safetyMargin.isFinite ? max(0, safetyMargin) : 60
    }

    public var count: Int { entries.count }

    public mutating func ticket(for key: Key, now: Date = Date()) -> Ticket? {
        purgeExpired(now: now)
        guard let ticket = entries[key] else { return nil }
        touch(key)
        return ticket
    }

    public mutating func insert(_ ticket: Ticket, for key: Key, now: Date = Date()) {
        purgeExpired(now: now)
        invalidate(key)
        guard capacity > 0, usable(ticket, now: now) else { return }
        entries[key] = ticket
        touch(key)
        while entries.count > capacity, let oldest = recency.first { invalidate(oldest) }
    }

    public mutating func invalidate(_ key: Key) {
        entries.removeValue(forKey: key)
        recency.removeAll { $0 == key }
    }

    public mutating func removeAll() {
        entries.removeAll()
        recency.removeAll()
    }

    private func usable(_ ticket: Ticket, now: Date) -> Bool {
        let remaining = ticket.expiresAt.timeIntervalSince(now)
        return remaining.isFinite && remaining > safetyMargin
    }

    private mutating func purgeExpired(now: Date) {
        entries = entries.filter { usable($0.value, now: now) }
        recency.removeAll { entries[$0] == nil }
    }

    private mutating func touch(_ key: Key) {
        recency.removeAll { $0 == key }
        recency.append(key)
    }
}
