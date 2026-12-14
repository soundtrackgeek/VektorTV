import AVKit
import XCTest
import VLCKit
@testable import VektorTV_tvOS

final class NativePlayerTests: XCTestCase {
    func testLiveVideoFreezeWithContinuingAudio() {
        var progress = LiveProgress()
        for second in 0...120 {
            XCTAssertFalse(progress.stalled(at: .seconds(second), video: true))
        }
        XCTAssertFalse(progress.stalled(at: .seconds(131), video: false, audio: true))
        XCTAssertTrue(progress.stalled(at: .seconds(132), video: false, audio: true))
        XCTAssertFalse(progress.stalled(at: .seconds(133), video: true))
    }

    func testAudioOnlyAndPauseDoNotTriggerRecovery() {
        var progress = LiveProgress()
        XCTAssertFalse(progress.stalled(at: .seconds(60), video: false, audio: true))
        XCTAssertFalse(progress.stalled(at: .seconds(61), video: true))
        XCTAssertFalse(progress.stalled(at: .seconds(180), video: false, paused: true))
        XCTAssertFalse(progress.stalled(at: .seconds(191), video: false))
        XCTAssertTrue(progress.stalled(at: .seconds(192), video: false))
    }

    func testLiveRetriesAreBounded() {
        var retries = LiveRetries()
        XCTAssertTrue(retries.allow(at: .zero))
        XCTAssertTrue(retries.allow(at: .seconds(60)))
        XCTAssertFalse(retries.allow(at: .seconds(299)))
        XCTAssertTrue(retries.allow(at: .seconds(300)))
        XCTAssertFalse(retries.allow(at: .seconds(301)))
    }

    @MainActor
    func testReopeningNorwayHDRequestsFreshPageDuringGuideRefresh() {
        let library = LibraryStore()
        let norway = Country(code: "no", name: "Norway", count: 90, groups: [], favorite: false)
        library.isLoadingGuide = true
        library.openCountry(norway, group: "NO| HD")
        let first = library.countrySelection
        library.total = 90
        library.openCountry(norway, group: "NO| HD")
        XCTAssertNotEqual(first, library.countrySelection)
        XCTAssertEqual(library.total, 0)
        XCTAssertEqual(library.channelQuery.country, "no")
        XCTAssertEqual(library.channelQuery.group, "NO| HD")
    }

    @MainActor
    func testFallbackCallbacksAndActiveTeardown() async throws {
        // Local PCM audio makes this independent of provider availability/codecs.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        var wav = Data()
        func word(_ value: UInt32, bytes: Int = 4) {
            for byte in 0..<bytes { wav.append(UInt8(truncatingIfNeeded: value >> (byte * 8))) }
        }
        let sampleRate: UInt32 = 44100
        let samples = sampleRate * 3
        wav.append(Data("RIFF".utf8)); word(36 + samples * 2)
        wav.append(Data("WAVEfmt ".utf8)); word(16); word(1, bytes: 2); word(1, bytes: 2)
        word(sampleRate); word(sampleRate * 2); word(2, bytes: 2); word(16, bytes: 2)
        wav.append(Data("data".utf8)); word(samples * 2)
        for sample in 0..<samples {
            let amplitude = Int16(sin(Double(sample) * 440 * 2 * .pi / Double(sampleRate)) * 8000)
            word(UInt32(UInt16(bitPattern: amplitude)), bytes: 2)
        }
        try wav.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let store = PlaybackStore()
        for _ in 0..<5 {
            let playing = expectation(description: "VLC reached playing on main queue")
            playing.assertForOverFulfill = false
            var fallback: VLCMediaPlayer? = VLCMediaPlayer(options: ["--quiet", "--no-video-title-show"])
            weak var released = fallback
            let observer = NotificationCenter.default.addObserver(forName: VLCMediaPlayer.stateChangedNotification,
                                                                  object: fallback, queue: nil) { notification in
                XCTAssertTrue(Thread.isMainThread, "VLC callbacks must leave the locked decoder thread")
                if (notification.object as? VLCMediaPlayer)?.state == .playing { playing.fulfill() }
            }
            fallback?.media = VLCMedia(url: url)
            fallback?.drawable = store.fallbackSurface
            store.fallbackPlayer = fallback
            fallback?.play()
            await fulfillment(of: [playing], timeout: 10)
            let deadline = Date.now.addingTimeInterval(5)
            while (fallback?.media?.statistics.decodedAudio ?? 0) == 0 && Date.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertGreaterThan(fallback?.media?.statistics.decodedAudio ?? 0, 0)
            // This is the same stop/release path used for channel changes and errors.
            store.stop()
            fallback = nil
            let releaseDeadline = Date.now.addingTimeInterval(5)
            while released != nil && Date.now < releaseDeadline { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertNil(released, "Stopping must release the player after pending callbacks")
            NotificationCenter.default.removeObserver(observer)
        }
    }

    @MainActor
    func testChannelFlipCompletionsReturnToMainThreadAfterAsyncLookup() async {
        let controller = AVPlayerViewController()
        for direction in [1, -1] {
            for succeeded in [true, false] {
                let completed = expectation(description: "Channel flip \(direction), success \(succeeded)")
                let coordinator = NativePlayer.Coordinator(onExit: {}, onZap: { requestedDirection in
                    XCTAssertEqual(requestedDirection, direction)
                    // Neighbour lookup and stream preflight suspend before AVKit dismisses its UI.
                    try? await Task.sleep(for: .milliseconds(10))
                    return succeeded
                })
                let completion: (Bool) -> Void = { result in
                    XCTAssertTrue(Thread.isMainThread, "AVKit dismisses its swipe interstitial in this callback")
                    XCTAssertEqual(result, succeeded)
                    completed.fulfill()
                }
                if direction == 1 {
                    coordinator.playerViewController(controller, skipToNextChannel: completion)
                } else {
                    coordinator.playerViewController(controller, skipToPreviousChannel: completion)
                }
                await fulfillment(of: [completed], timeout: 5)
            }
        }
    }

    @MainActor
    func testExternalMetadataIncludesChannelAndProgrammeDetails() async throws {
        let now = Programme(
            channelId: "ch-1",
            title: "Dagsrevyen",
            description: "Evening news broadcast.",
            start: 1_700_000_000,
            end: 1_700_003_600,
            category: "News"
        )
        let channel = Channel(
            id: "ch-1",
            name: "NRK1 HD",
            group: "Norway",
            logo: nil,
            epgId: "nrk1",
            streamId: 1,
            favorite: false,
            lastWatched: nil,
            now: now,
            next: nil
        )
        let withProgramme = PlaybackStore.externalMetadata(for: channel, programme: now)
        let title1 = try await withProgramme.first { $0.identifier == .commonIdentifierTitle }?.load(.stringValue)
        let desc1 = try await withProgramme.first { $0.identifier == .commonIdentifierDescription }?.load(.stringValue)
        XCTAssertEqual(title1, "Dagsrevyen")
        XCTAssertEqual(desc1, "NRK1 HD\nEvening news broadcast.")

        let withoutProgramme = PlaybackStore.externalMetadata(for: channel, programme: nil)
        let title2 = try await withoutProgramme.first { $0.identifier == .commonIdentifierTitle }?.load(.stringValue)
        let desc2 = try await withoutProgramme.first { $0.identifier == .commonIdentifierDescription }?.load(.stringValue)
        XCTAssertEqual(title2, "NRK1 HD")
        XCTAssertEqual(desc2, "NRK1 HD")
    }
}
