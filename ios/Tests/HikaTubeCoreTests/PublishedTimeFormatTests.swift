import XCTest
@testable import HikaTubeCore

final class PublishedTimeFormatTests: XCTestCase {
    private let timestamp = "2026-11-06T12:00:00Z"

    func testISOPrecisionsAndTimeZonesReferToTheSameInstant() throws {
        let canonical = try XCTUnwrap(PublishedTimeFormat.date(from: timestamp))
        for value in ["2026-11-06T12:00:00.000Z", "2026-11-06T04:00:00-08:00", " 2026-11-06T12:00:00Z "] {
            XCTAssertEqual(PublishedTimeFormat.date(from: value), canonical)
        }
    }

    func testRelativeAgesUseTheLargestCompleteUnitAndCorrectSingular() throws {
        let published = try XCTUnwrap(PublishedTimeFormat.date(from: timestamp))
        let cases: [(TimeInterval, String)] = [
            (0, "Just now"), (59.9, "Just now"), (60, "1 minute ago"),
            (3_599, "59 minutes ago"), (3_600, "1 hour ago"), (10_800, "3 hours ago"),
            (86_400, "1 day ago"), (6 * 86_400, "6 days ago"), (7 * 86_400, "1 week ago"),
            (30 * 86_400, "1 month ago"), (365 * 86_400, "1 year ago"),
            (2 * 365 * 86_400, "2 years ago")
        ]
        for (elapsed, expected) in cases {
            XCTAssertEqual(PublishedTimeFormat.relative(publishedAt: timestamp, now: published.addingTimeInterval(elapsed)), expected)
        }
    }

    func testCanonicalTimestampWinsOverProviderAgeAndFutureDatesAreNotPastUploads() throws {
        let published = try XCTUnwrap(PublishedTimeFormat.date(from: timestamp))
        XCTAssertEqual(PublishedTimeFormat.relative(publishedAt: timestamp, providerText: "4 years ago",
                                                  now: published.addingTimeInterval(7_200)), "2 hours ago")
        XCTAssertNil(PublishedTimeFormat.relative(publishedAt: timestamp, providerText: "4 years ago",
                                                 now: published.addingTimeInterval(-60)))
        XCTAssertNil(PublishedTimeFormat.relative(publishedAt: timestamp, now: Date(timeIntervalSince1970: .infinity)))
        XCTAssertNil(PublishedTimeFormat.relative(publishedAt: timestamp, now: Date(timeIntervalSince1970: 1e100)))
    }

    func testMissingOrInvalidDatesOmitAgeOrUseOnlyBoundedSuppliedText() {
        for value in [nil, "", "not a date", "yesterday", "2026-11-06", "2026-13-06T12:00:00Z", "2026-02-30T12:00:00Z", "2026-11-06T25:00:00Z", "2026-11-06T12:00:00Zjunk"] {
            XCTAssertNil(PublishedTimeFormat.date(from: value))
            XCTAssertNil(PublishedTimeFormat.relative(publishedAt: value))
            XCTAssertEqual(PublishedTimeFormat.relative(publishedAt: value, providerText: "  3 hours ago  "), "3 hours ago")
        }
        XCTAssertNil(PublishedTimeFormat.relative(publishedAt: nil, providerText: " \n\t "))
        XCTAssertEqual(PublishedTimeFormat.relative(publishedAt: nil, providerText: " 3\nhours\u{0000} ago "), "3 hours ago")
        XCTAssertEqual(PublishedTimeFormat.relative(publishedAt: nil, providerText: String(repeating: "x", count: 100))?.count, 80)
    }

    func testOptionalProviderTextDecodesWithoutChangingLegacyVideoContract() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let base = #"{"id":"abcdefghijk","title":"A video","channel":"A channel""#
        let legacy = try decoder.decode(Video.self, from: Data((base + "}").utf8))
        XCTAssertNil(legacy.publishedTimeText)
        let provider = try decoder.decode(Video.self, from: Data((base + #", "published_time_text":"3 hours ago"}"#).utf8))
        XCTAssertNil(provider.publishedAt)
        XCTAssertEqual(provider.publishedTimeText, "3 hours ago")
    }
}
