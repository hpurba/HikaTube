import XCTest
@testable import HikaTubeCore

final class StreamTicketCacheTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let revision = UUID()

    private func key(_ id: String, origin: String = "https://mini.example", revision: UUID? = nil) -> StreamTicketCache.Key {
        .init(backendOrigin: origin, revision: revision ?? self.revision, queueID: id)
    }

    private func ticket(_ id: String, remaining: TimeInterval = 3_600) -> StreamTicketCache.Ticket {
        .init(url: URL(string: "https://public.example/stream/" + id)!, expiresAt: now.addingTimeInterval(remaining))
    }

    func testReuseRequiresMoreThanTheExpirySafetyMargin() {
        var cache = StreamTicketCache()
        let item = key("one")
        let value = ticket("one", remaining: 61)
        cache.insert(value, for: item, now: now)
        XCTAssertEqual(cache.ticket(for: item, now: now), value)
        XCTAssertNil(cache.ticket(for: item, now: now.addingTimeInterval(1)))
        XCTAssertEqual(cache.count, 0)
        for remaining: TimeInterval in [-1, 0, 59, 60] {
            cache.insert(ticket("one", remaining: remaining), for: item, now: now)
            XCTAssertNil(cache.ticket(for: item, now: now))
        }
    }

    func testOriginRevisionAndQueueIdentityCannotShareTickets() {
        var cache = StreamTicketCache()
        let item = key("one")
        let value = ticket("one")
        cache.insert(value, for: item, now: now)
        XCTAssertNil(cache.ticket(for: key("two"), now: now))
        XCTAssertNil(cache.ticket(for: key("one", origin: "https://other.example"), now: now))
        XCTAssertNil(cache.ticket(for: key("one", revision: UUID()), now: now))
        XCTAssertEqual(cache.ticket(for: item, now: now)?.url.host, "public.example", "Public stream host may differ from the private request origin")
    }

    func testEvictionIsBoundedToFourAndPreservesRecentlyUsedTickets() {
        var cache = StreamTicketCache(capacity: 100)
        for id in ["one", "two", "three", "four"] { cache.insert(ticket(id), for: key(id), now: now) }
        XCTAssertEqual(cache.count, 4)
        XCTAssertNotNil(cache.ticket(for: key("one"), now: now))
        cache.insert(ticket("five"), for: key("five"), now: now)
        XCTAssertEqual(cache.count, 4)
        XCTAssertNil(cache.ticket(for: key("two"), now: now))
        for id in ["one", "three", "four", "five"] { XCTAssertNotNil(cache.ticket(for: key(id), now: now)) }
    }

    func testInvalidationAndReplacementNeverReturnThePreviousTicket() {
        var cache = StreamTicketCache()
        let item = key("one")
        cache.insert(ticket("old"), for: item, now: now)
        cache.insert(ticket("new"), for: item, now: now)
        XCTAssertEqual(cache.count, 1)
        XCTAssertEqual(cache.ticket(for: item, now: now)?.url.lastPathComponent, "new")
        cache.invalidate(item)
        XCTAssertNil(cache.ticket(for: item, now: now))
        cache.insert(ticket("three"), for: key("three"), now: now)
        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
        XCTAssertNil(cache.ticket(for: key("three"), now: now))
    }

    func testAnUnusableReplacementCannotLeaveAnOldTicketBehind() {
        var cache = StreamTicketCache()
        let item = key("one")
        cache.insert(ticket("old"), for: item, now: now)
        cache.insert(ticket("expired", remaining: -1), for: item, now: now)
        XCTAssertNil(cache.ticket(for: item, now: now))
        cache.insert(.init(url: ticket("invalid").url, expiresAt: Date(timeIntervalSince1970: .infinity)), for: item, now: now)
        XCTAssertEqual(cache.count, 0)
    }
}
