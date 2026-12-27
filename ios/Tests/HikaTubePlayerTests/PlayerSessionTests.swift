import XCTest
import AVFoundation
import Combine
import HikaTubeCore
@testable import HikaTube

/// Local silent audio exercises AVPlayer notification/lifecycle wiring only.
/// These checks do not establish video, server streaming, or device playback acceptance.
final class PlayerSessionTests: XCTestCase {
    @MainActor
    func testPlayingClockDoesNotRepublishUnchangedControlAndMediaProperties() async throws {
        let fixture = try SilentAudioFixture(duration: 4)
        defer { fixture.remove() }
        let session = PlayerSession(url: fixture.url) { _ in }
        defer { session.stop() }
        session.start()
        let readyDeadline = ProcessInfo.processInfo.systemUptime + 10
        while (!session.isReady || session.currentTime < 0.3) && ProcessInfo.processInfo.systemUptime < readyDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(session.isReady, session.playbackDiagnostics)
        XCTAssertGreaterThan(session.duration, 0, session.playbackDiagnostics)
        let initialTime = session.currentTime
        var stableChanges = 0
        var clockChanges = 0
        let observations = [
            session.$isReady.dropFirst().sink { _ in stableChanges += 1 },
            session.$duration.dropFirst().sink { _ in stableChanges += 1 },
            session.$selectedSpeed.dropFirst().sink { _ in stableChanges += 1 },
            session.$currentTime.dropFirst().sink { _ in clockChanges += 1 }
        ]
        defer { observations.forEach { $0.cancel() } }
        let progressDeadline = ProcessInfo.processInfo.systemUptime + 5
        while session.currentTime < initialTime + 0.6 && ProcessInfo.processInfo.systemUptime < progressDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertGreaterThan(clockChanges, 1, session.playbackDiagnostics)
        XCTAssertEqual(stableChanges, 0, "A 250 ms progress tick must not publish unchanged metadata and controls.")
    }

    @MainActor
    func testReplacingItemsKeepsPlayerAndOnlyCompletesEachCurrentItemOnce() async throws {
        let fixture = try SilentAudioFixture()
        defer { fixture.remove() }
        let firstFinished = expectation(description: "First local audio item finished")
        var firstEvents: [PlaybackEvent] = []
        let session = PlayerSession(url: fixture.url) { event in
            firstEvents.append(event)
            if event == .finished { firstFinished.fulfill() }
        }
        defer { session.stop() }
        let originalPlayer = session.player
        let firstItem = try XCTUnwrap(session.player.currentItem)
        session.start()
        await fulfillment(of: [firstFinished], timeout: 15)
        XCTAssertEqual(firstEvents, [.started, .finished], session.playbackDiagnostics)
        XCTAssertEqual(session.completedVideoCount, 1, session.playbackDiagnostics)
        XCTAssertGreaterThanOrEqual(session.endNotificationCount, 1, "A genuine AVPlayer end must reach the observer. " + session.playbackDiagnostics)

        // Duplicate callbacks from the previous item must not affect its replacement.
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: firstItem)
        let secondFinished = expectation(description: "Replacement local audio item finished")
        var secondEvents: [PlaybackEvent] = []
        session.replace(url: fixture.url, reportPlayback: { event in
            secondEvents.append(event)
            if event == .finished { secondFinished.fulfill() }
        }, autoplay: false)
        let secondItem = try XCTUnwrap(session.player.currentItem)
        XCTAssertTrue(session.player === originalPlayer)
        XCTAssertFalse(secondItem === firstItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: firstItem)
        await settleMainActor()
        XCTAssertEqual(session.completedVideoCount, 1)
        XCTAssertTrue(secondEvents.isEmpty, session.playbackDiagnostics)
        XCTAssertEqual(session.endNotificationCount, 0, "Old item callbacks must not reach the replacement. " + session.playbackDiagnostics)

        session.start()
        await fulfillment(of: [secondFinished], timeout: 15)
        XCTAssertEqual(secondEvents, [.started, .finished], session.playbackDiagnostics)
        XCTAssertEqual(session.completedVideoCount, 2, session.playbackDiagnostics)
        XCTAssertGreaterThanOrEqual(session.endNotificationCount, 1, "The replacement must naturally finish. " + session.playbackDiagnostics)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: secondItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: secondItem)
        await settleMainActor()
        XCTAssertEqual(session.completedVideoCount, 2)
        XCTAssertEqual(secondEvents.filter { $0 == .finished }.count, 1)
    }

    @MainActor
    func testPrematureNotificationDoesNotSuppressTheLaterNaturalFinish() async throws {
        let fixture = try SilentAudioFixture()
        defer { fixture.remove() }
        let finished = expectation(description: "Real progress can finish after a rejected notification")
        var events: [PlaybackEvent] = []
        let session = PlayerSession(url: fixture.url) { event in
            events.append(event)
            if event == .finished { finished.fulfill() }
        }
        defer { session.stop() }
        let item = try XCTUnwrap(session.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        await settleMainActor()
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(session.completedVideoCount, 0)
        session.start()
        await fulfillment(of: [finished], timeout: 15)
        XCTAssertEqual(events, [.started, .finished], session.playbackDiagnostics)
        XCTAssertEqual(session.completedVideoCount, 1, session.playbackDiagnostics)
        XCTAssertGreaterThanOrEqual(session.endNotificationCount, 2, "A natural end must follow the rejected premature notification. " + session.playbackDiagnostics)
    }

    @MainActor
    func testStopDisconnectsQueuedAndSubsequentItemCallbacks() async throws {
        let fixture = try SilentAudioFixture(duration: 3)
        defer { fixture.remove() }
        let started = expectation(description: "Local audio actually advances before stopping")
        var events: [PlaybackEvent] = []
        let session = PlayerSession(url: fixture.url) { event in
            events.append(event)
            if event == .started { started.fulfill() }
        }
        defer { session.stop() }
        let item = try XCTUnwrap(session.player.currentItem)
        session.start()
        await fulfillment(of: [started], timeout: 15)

        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        session.stop()
        NotificationCenter.default.post(name: AVPlayerItem.timeJumpedNotification, object: item)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        await settleMainActor()
        XCTAssertEqual(events, [.started])
        XCTAssertEqual(session.completedVideoCount, 0)
        XCTAssertEqual(session.player.rate, 0)
    }

    @MainActor
    func testSeekingToEndDoesNotReportWatchedCompletion() async throws {
        let fixture = try SilentAudioFixture(duration: 4)
        defer { fixture.remove() }
        let started = expectation(description: "Audio actually advances before seeking")
        var events: [PlaybackEvent] = []
        let session = PlayerSession(url: fixture.url) { event in
            events.append(event)
            if event == .started { started.fulfill() }
        }
        defer { session.stop() }
        session.start()
        await fulfillment(of: [started], timeout: 15)
        let item = try XCTUnwrap(session.player.currentItem)
        session.seek(to: 4)
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while session.player.currentTime().seconds < 3.5 && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThanOrEqual(session.player.currentTime().seconds, 3.5, session.playbackDiagnostics)
        // Some formats emit an end event for an endpoint seek. Even when one
        // arrives, skipped content must not acquire the one-hour finish deadline.
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        await settleMainActor()
        XCTAssertEqual(events, [.started], session.playbackDiagnostics)
        XCTAssertEqual(session.completedVideoCount, 0, session.playbackDiagnostics)
    }

    @MainActor
    func testRevokedLocalFileCanBeReplacedWithFreshObservedPlayback() async throws {
        let fixture = try SilentAudioFixture()
        defer { fixture.remove() }
        let firstStarted = expectation(description: "First local file actually plays")
        var firstEvents: [PlaybackEvent] = []
        let session = PlayerSession(url: fixture.url) { event in
            firstEvents.append(event)
            if event == .started { firstStarted.fulfill() }
        }
        defer { session.stop() }
        let player = session.player
        session.start()
        await fulfillment(of: [firstStarted], timeout: 15)
        session.stop(error: "This local copy expired.")
        XCTAssertNil(player.currentItem, "Revocation must release the open local file, including native fullscreen playback.")
        XCTAssertNotNil(session.error)
        XCTAssertEqual(firstEvents, [.started])

        let finished = expectation(description: "Fresh file has playback observation after revocation")
        var freshEvents: [PlaybackEvent] = []
        session.replace(url: fixture.url) { event in
            freshEvents.append(event)
            if event == .finished { finished.fulfill() }
        }
        XCTAssertTrue(session.player === player)
        await fulfillment(of: [finished], timeout: 15)
        XCTAssertNil(session.error)
        XCTAssertEqual(freshEvents, [.started, .finished], session.playbackDiagnostics)
        XCTAssertEqual(session.completedVideoCount, 1, session.playbackDiagnostics)
    }

    @MainActor private func settleMainActor() async {
        // Let AVPlayer's asynchronous state changes settle without blocking its main queue.
        try? await Task.sleep(for: .milliseconds(100))
    }
}

private struct SilentAudioFixture {
    let directory: URL
    let url: URL

    init(duration: Double = 1.2) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("HikaTube-player-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("silent.wav")
        let sampleRate: UInt32 = 16_000
        let audioBytes = UInt32(Double(sampleRate) * duration) * 2
        var wav = Data("RIFF".utf8)
        wav.appendLittleEndian(UInt32(36) + audioBytes)
        wav.append(Data("WAVEfmt ".utf8))
        wav.appendLittleEndian(UInt32(16))
        wav.appendLittleEndian(UInt16(1)) // PCM
        wav.appendLittleEndian(UInt16(1)) // Mono
        wav.appendLittleEndian(sampleRate)
        wav.appendLittleEndian(sampleRate * 2)
        wav.appendLittleEndian(UInt16(2))
        wav.appendLittleEndian(UInt16(16))
        wav.append(Data("data".utf8))
        wav.appendLittleEndian(audioBytes)
        wav.append(Data(repeating: 0, count: Int(audioBytes)))
        try wav.write(to: url)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var value = value.littleEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }
}
