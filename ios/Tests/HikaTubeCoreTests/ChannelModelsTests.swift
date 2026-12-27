import XCTest
@testable import HikaTubeCore

final class ChannelModelsTests: XCTestCase {
    private func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: Data(text.utf8))
    }

    func testVideoWithoutChannelIdentityRemainsCompatible() throws {
        let video = try decode(Video.self, #"{"id":"video","title":"Title","channel":"Display name"}"#)
        XCTAssertNil(video.navigableChannelID)
        XCTAssertNil(video.channelThumbnailUrl)
    }

    func testProviderChannelIdentityAndAvatarDecode() throws {
        let video = try decode(Video.self, #"{"id":"video","title":"Title","channel":"Display name","channel_id":"UCabcdefghijklmnopqrstuv","channel_thumbnail_url":"https://example.com/avatar.jpg"}"#)
        XCTAssertEqual(video.navigableChannelID, "UCabcdefghijklmnopqrstuv")
        XCTAssertEqual(video.channelThumbnailUrl, "https://example.com/avatar.jpg")
        XCTAssertFalse(Channel.isValidID("@display-name"))
        XCTAssertFalse(Channel.isValidID("Display name"))
        XCTAssertFalse(Channel.isValidID("UCabcdefghijklmnopqrstuv/"))
    }

    func testHiddenChannelCountsRemainUnknownAndSubscriptionIsSeparate() throws {
        let channel = try decode(Channel.self, #"{"id":"UCabcdefghijklmnopqrstuv","title":"Channel","subscriber_count":null,"video_count":12}"#)
        XCTAssertNil(channel.subscriberCount)
        XCTAssertEqual(channel.videoCount, 12)
        let subscription = try decode(ChannelSubscription.self, #"{"channel_id":"UCabcdefghijklmnopqrstuv","subscribed":true}"#)
        XCTAssertEqual(subscription.channelId, channel.id)
        XCTAssertTrue(subscription.subscribed)
    }
}
