import AVFoundation
import XCTest
import MediaPlayer
import os
@testable import OnePlayMusic

final class PlaybackTests: XCTestCase {
    /// An OSStatus from a failed byte callback cannot establish that the recording was unreadable.
    func testReadFailureWinsOverDecoderRejection() {
        for reason in [PlaybackFailure.failed("unreadable"), .cancelled, .missingRecording] {
            let result = MP3RangeDecoder.open(bytes: 65536) { _, _ in .failure(reason) }
            guard case .failure(let failure) = result else { return XCTFail("Decoder accepted an empty stream") }
            XCTAssertEqual(failure, reason)
        }
        for size: Int64 in [0, 65536] {
            let invalid = MP3RangeDecoder.open(bytes: size) { _, count in .success(Data(count: count)) }
            guard case .failure(.unreadable) = invalid else { return XCTFail("Expected a codec rejection") }
        }
    }

    func testOnlyConfirmedInputErrorsCanSkipARecording() {
        XCTAssertNil(MP3RangeDecoder.decoderFailure(noErr))
        for status in [kAudioFileInvalidFileError, kAudioCodecBadDataError, kAudioFileUnsupportedDataFormatError] {
            XCTAssertEqual(MP3RangeDecoder.decoderFailure(status), .unreadable)
        }
        var failures: [OSStatus] = [kAudio_MemFullError, kAudioFileUnspecifiedError, OSStatus.max]
        #if os(iOS)
        failures += [kAudioConverterErr_HardwareInUse, kAudioConverterErr_NoHardwarePermission]
        #endif
        for status in failures {
            guard case .failed = MP3RangeDecoder.decoderFailure(status) else { return XCTFail("Unexpected skip for \(status)") }
        }
    }

    /// An early Next can have only the opening and final blocks resident. Use actual MPEG audio
    /// without a Xing/Info index and deny every read in between until the first PCM is audible.
    func testUnindexedMP3StartsWithOnlyOpeningAndTail() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "AudibleTail", withExtension: "mp3"))
        let tone = try Data(contentsOf: url)
        // Skip this fixture's 44-byte ID3 header when repeating its 80 complete MPEG frames.
        var song = tone
        // At 23 repetitions only 2,880 frames follow the last four-second boundary.
        for _ in 1..<23 { song.append(tone.dropFirst(44)) }
        let size = song.count
        let tail = (size - 1) / MediaRanges.block * MediaRanges.block
        var openingOnly = true
        let decoder = try MP3RangeDecoder.open(bytes: Int64(size)) { offset, count in
            let range = Int(offset)..<(Int(offset) + count)
            guard !openingOnly || range.upperBound <= MediaRanges.openingPrefix || range.lowerBound >= tail else {
                return .failure(.failed("Read beyond the cached opening before playing"))
            }
            return .success(song.subdata(in: range))
        }.get()
        let (first, final) = try decoder.decodePlaybackChunk(4 * 44_100, at: nil).get()
        XCTAssertFalse(final)
        XCTAssertEqual(first.frameLength, 4 * 44_100)
        let samples = UnsafeBufferPointer(start: try XCTUnwrap(first.floatChannelData)[0], count: Int(first.frameLength))
        XCTAssertTrue(samples.contains { abs($0) > 0.5 })
        openingOnly = false
        var played = Int64(first.frameLength)
        while true {
            let (pcm, final) = try decoder.decodePlaybackChunk(4 * 44_100, at: nil).get()
            played += Int64(pcm.frameLength)
            if final {
                XCTAssertGreaterThanOrEqual(pcm.frameLength, 6615 + 88)
                break
            }
        }
        XCTAssertEqual(played, 23 * 80 * 1152)
        XCTAssertEqual(decoder.frames, played)
    }

    /// Touching an older block keeps it through eviction. Switching identities and clearing isolate playback bytes.
    func testCompressedCacheEvictionAndIdentity() {
        let block = MediaRanges.block
        let pool = MediaPool(capacity: block * 2)
        let first = MediaPool.File(drive: "a", item: "1", version: "v", size: Int64(block*2))
        let next = MediaPool.File(drive: "b", item: "1", version: "v", size: Int64(block*2))
        let data = Data(repeating: 7, count: block)
        pool.store(data, for: first, at: 0)
        pool.store(data, for: first, at: Int64(block))
        XCTAssertNil(pool.read(next, at: 0))
        XCTAssertEqual(pool.read(first, at: 0), data)
        pool.store(data, for: next, at: 0)
        XCTAssertNil(pool.read(first, at: Int64(block)))
        XCTAssertEqual(pool.read(first, at: 0), data)
        pool.clear()
        XCTAssertNil(pool.read(next, at: 0))
        XCTAssertNil(pool.read(first, at: 0))
    }

    /// Promotion preserves the decoder's object identity. Size catches truncated objects with a reused tag.
    func testRenewalRequiresOriginalVersionAndSize() throws {
        let original = MediaLocation(url: URL(string: "https://example.test/one")!, etag: "graph-v1", size: 200)
        let nextURL = URL(string: "https://example.test/two")!
        let ranges = try XCTUnwrap(MediaRanges(original, speculative: true, trace: { _ in }))
        ranges.promote()
        XCTAssertFalse(ranges.speculative)
        for changed in [MediaLocation(url: nextURL, etag: "graph-v2", size: 200),
                        MediaLocation(url: nextURL, etag: "graph-v1", size: 201)] {
            let stale = try XCTUnwrap(MediaRanges(original, speculative: false, trace: { _ in }))
            guard case .failure(.failed) = stale.renewLocation(using: { .success(changed) }) else {
                return XCTFail("A different recording was admitted")
            }
            XCTAssertNil(stale.admission)
            XCTAssertEqual(stale.read(0, 1), .failure(.cancelled))
        }
        try ranges.renewLocation { .success(MediaLocation(url: nextURL, etag: original.etag, size: original.size)) }.get()
        XCTAssertEqual(ranges.specBytes, 0)
        ranges.cancel()
        XCTAssertEqual(ranges.read(0, 1), .failure(.cancelled))
    }

    func testImmutableMissingRecordingsDoNotRenew() throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PinCDN.self]
        let pool = MediaPool(configuration: configuration)
        for path in ["missing", "gone"] {
            let location = MediaLocation(url: URL(string: "https://pin.test/" + path)!, etag: path,
                                         size: 512_000, immutable: true)
            let reader = try XCTUnwrap(MediaRanges(location, item: path, pool: pool, speculative: false, trace: { _ in }, renew: { _ in
                XCTFail("An absent immutable recording has no URL to renew")
                return .failure(.failed("unexpected renewal"))
            }))
            XCTAssertEqual(reader.read(0, 1), .failure(.missingRecording))
            reader.cancelAndDrain()
        }
    }

    /// A high-bitrate opening makes a headerless VBR song look short. A relative skip can still land in it.
    func testRelativeSkipCanPassProvisionalDuration() async throws {
        let high = Data([0xff, 0xfb, 0xe0, 0]) + Data(repeating: 0, count: 1040)
        let low = Data([0xff, 0xfb, 0x10, 0]) + Data(repeating: 0, count: 100)
        var song = Data()
        for _ in 0..<900 { song.append(high) }
        for _ in 0..<4000 { song.append(low) }
        let pool = MediaPool()
        let media = MediaLocation(url: URL(string: "https://audio.test/uneven")!, etag: "v1", size: Int64(song.count))
        let tracks = ["A", "B"].map { IndexedTrack(driveId: "d", itemId: $0, path: [$0]) }
        for track in tracks {
            let file = MediaPool.File(drive: "d", item: track.itemId, version: media.etag, size: media.size)
            for offset in stride(from: 0, to: song.count, by: MediaRanges.block) {
                pool.store(song.subdata(in: offset..<min(offset + MediaRanges.block, song.count)), for: file, at: Int64(offset))
            }
        }
        let player = NativePlayback(pool: pool) { _, _, _, _ in .success(media) }
        defer { player.stop() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        let before = try await waitFor(player) { $0["state"] as? String == "playing" }
        XCTAssertLessThan(try XCTUnwrap(before["duration"] as? Double), 50)
        try player.apply("skip", item: try XCTUnwrap(before["item"] as? String), seconds: 50)
        _ = try await waitFor(player) { $0["path"] as? [String] == ["A"] && $0["state"] as? String == "playing" && ($0["position"] as? Double ?? 0) >= 50 }
    }

    func testOfflineAdmissionDoesNotReplaceQueueOrOpenMedia() {
        let player = NativePlayback { _, _, _, _ in XCTFail("Unexpected lookup"); return .failure(.unavailable) }
        player.setOfflineAvailability([])
        let track = IndexedTrack(driveId: "drive", itemId: "item")
        guard case .failure(.unavailableOffline) = player.start(tracks: [track], delaySeconds: 0, nearEnd: false, forceRefresh: false)
        else { return XCTFail("Expected an offline admission failure") }
        XCTAssertNil(player.snapshot["item"])
    }

    func testOfflineResumeDeclinesOnlyTheCurrentItem() async throws {
        let (player, tracks) = try liveQueue()
        defer { player.stop() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        let sample = try await waitFor(player) { $0["state"] as? String == "playing" }
        let item = try XCTUnwrap(sample["item"] as? String)
        try player.apply("pause", item: item, seconds: nil)
        player.setOfflineAvailability([])
        guard case .failure(.ignored) = try player.applyFromPage("play", item: "stale", seconds: nil)
        else { return XCTFail("A stale tap must be ignored") }
        guard case .failure(.unavailableOffline) = try player.applyFromPage("play", item: item, seconds: nil)
        else { return XCTFail("The current item has no offline copy") }
        XCTAssertFalse(try player.applyRemote("play"))
        XCTAssertEqual(player.snapshot["state"] as? String, "paused")
    }

    /// The Info frame count can overestimate the playable MP3 duration. Exercise a real zero-frame seek.
    func testScrubPastLastPlayableSample() async throws {
        let tone = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "ScaleTone", withExtension: "mp3"))
        var data = try Data(contentsOf: tone)
        let info = try XCTUnwrap(data.range(of: Data("Info".utf8))).upperBound
        let frames = info+4..<info+8 // 269 MPEG frames in this CBR fixture; advertise twelve more.
        XCTAssertEqual(Array(data[frames]), [0, 0, 1, 13])
        data.replaceSubrange(frames, with: [0, 0, 1, 25])
        let song = data
        let decoder = try MP3RangeDecoder.open(bytes: Int64(song.count)) { start, count in
            .success(song.subdata(in: Int(start)..<Int(start)+count))
        }.get()
        let target = decoder.frames - 11_025 // 250 ms before the advertised end
        XCTAssertEqual(try decoder.decode(44_100, at: target).get().frameLength, 0)
        let pool = MediaPool()
        let media = MediaLocation(url: URL(string: "https://audio.test/short")!, etag: "v1", size: Int64(song.count))
        let tracks = ["A","B"].map { IndexedTrack(driveId: "d", itemId: $0, path: [$0]) }
        for track in tracks {
            pool.store(song, for: .init(drive: "d", item: track.itemId, version: media.etag, size: media.size), at: 0)
        }
        let player = NativePlayback(pool: pool) { _,_,_,_ in .success(media) }
        defer { player.stop() }
        func waitForState(_ state: String, track: String) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let sample = player.snapshot
                if sample["state"] as? String == state, sample["path"] as? [String] == [track] { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Expected \(state) on \(track), got \(player.snapshot)")
        }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        try await waitForState("playing", track: "A")
        let item = try XCTUnwrap(player.snapshot["item"] as? String)
        try player.apply("seek", item: item, seconds: Double(target) / 44_100)
        try await waitForState("playing", track: "B")
        let last = try XCTUnwrap(player.snapshot["item"] as? String)
        try player.apply("seek", item: last, seconds: Double(target) / 44_100)
        try await waitForState("ended", track: "B")
    }

    /// A playing end scrub completes the occurrence without reopening its audible tail.
    func testEndScrubSkipsAudibleTail() async throws {
        // 80 complete MP3 frames of a 440 Hz tone, cut on a packet boundary before the encoder padding.
        let tone = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "AudibleTail", withExtension: "mp3"))
        let song = try Data(contentsOf: tone)
        let size = Int64(song.count)
        let decoder = try MP3RangeDecoder.open(bytes: size) { start, count in .success(song.subdata(in: Int(start)..<Int(start)+count)) }.get()
        let tail = try decoder.decode(882, at: decoder.frames - 882).get()
        let samples = UnsafeBufferPointer(start: try XCTUnwrap(tail.floatChannelData)[0], count: Int(tail.frameLength))
        XCTAssertTrue(samples.contains { abs($0) > 0.5 })
        let duration = Double(decoder.frames) / 44_100
        let pool = MediaPool()
        let media = MediaLocation(url: URL(string: "https://audio.test/tone")!, etag: "v1", size: size)
        let tracks = ["A", "B"].map { IndexedTrack(driveId: "d", itemId: $0, path: [$0]) }
        for track in tracks {
            pool.store(song, for: .init(drive: "d", item: track.itemId, version: media.etag, size: size), at: 0)
        }
        let parkedItems = OSAllocatedUnfairLock(initialState: Set<String>())
        let player = NativePlayback(pool: pool) { _, item, _, _ in
            XCTAssertFalse(parkedItems.withLock { $0.contains(item) }, "Reopened the outgoing recording at EOF")
            return .success(media)
        }
        defer { player.stop() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        func playingItem(_ track: IndexedTrack) async throws -> String {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let state = player.snapshot
                if state["path"] as? [String] == track.path && state["state"] as? String == "playing" { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(player.snapshot["path"] as? [String], track.path)
            XCTAssertEqual(player.snapshot["state"] as? String, "playing")
            return try XCTUnwrap(player.snapshot["item"] as? String)
        }
        let first = try await playingItem(tracks[0])
        _ = parkedItems.withLock { $0.insert("A") }
        try player.apply("seek", item: first, seconds: duration + 1)
        let second = try await playingItem(tracks[1])
        // B already has a duration. Only the occurrence token protects it from A's late release.
        try player.apply("seek", item: first, seconds: duration)
        XCTAssertEqual(player.snapshot["item"] as? String, second)
        XCTAssertEqual(player.snapshot["state"] as? String, "playing")
        _ = parkedItems.withLock { $0.insert("B") }
        try player.apply("seek", item: second, seconds: duration)
        XCTAssertEqual(player.snapshot["state"] as? String, "ended")
        XCTAssertEqual(player.snapshot["position"] as? Double, duration)

        let last = try XCTUnwrap(player.snapshot["item"] as? String)
        try player.apply("seek", item: last, seconds: duration / 2)
        XCTAssertEqual(player.snapshot["state"] as? String, "paused")
        try player.apply("skip", item: last, seconds: 30)
        XCTAssertEqual(player.snapshot["position"] as? Double, duration)
        try player.apply("seek", item: last, seconds: duration)
        XCTAssertEqual(player.snapshot["state"] as? String, "paused")
        XCTAssertEqual(player.snapshot["position"] as? Double, duration)
        try player.apply("play", item: last, seconds: nil)
        // Explicit Play from the finished queue replays its last track. A playing skip past EOF finishes it.
        _ = parkedItems.withLock { $0.remove("B") }
        try player.apply("play", item: last, seconds: nil)
        let replay = try await playingItem(tracks[1])
        _ = parkedItems.withLock { $0.insert("B") }
        try player.apply("skip", item: replay, seconds: 30)
        XCTAssertEqual(player.snapshot["state"] as? String, "ended")
        XCTAssertEqual(player.snapshot["position"] as? Double, duration)
    }

    /// A wheel gesture can outlive a failure on the very same occurrence and token.
    func testEndScrubAfterFailureKeepsErrorOnCurrentTrack() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "AudibleTail", withExtension: "mp3"))
        let song = try Data(contentsOf: url)
        let media = MediaLocation(url: URL(string: "https://audio.test/tone")!, etag: "v1", size: Int64(song.count))
        let pool = MediaPool()
        let tracks = ["A","B"].map { IndexedTrack(driveId: "d", itemId: $0, path: [$0]) }
        for track in tracks {
            pool.store(song, for: .init(drive: "d", item: track.itemId, version: media.etag, size: media.size), at: 0)
        }
        let player = NativePlayback(pool: pool) { _, _, lookup, _ in
            if case .reuse(.some) = lookup { return .failure(.forbidden) }
            return .success(media)
        }
        defer { player.stop() }
        func waitForState(_ state: String) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while player.snapshot["state"] as? String != state && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(player.snapshot["state"] as? String, state)
        }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        try await waitForState("playing")
        let item = try XCTUnwrap(player.snapshot["item"] as? String)
        let duration = try XCTUnwrap(player.snapshot["duration"] as? Double)
        try player.apply("seek", item: item, seconds: duration / 2)
        try await waitForState("error")
        try player.apply("seek", item: item, seconds: duration)
        XCTAssertEqual(player.snapshot["state"] as? String, "error")
        XCTAssertEqual(player.snapshot["item"] as? String, item)
    }

    func testMediaAdmitsOnlyHTTPSWithoutEmbeddedCredentials() {
        for raw in ["http://example.test/raw", "https://user:password@example.test/raw", "file:///private/media.mp3"] {
            let source = MediaLocation(url: URL(string: raw)!, etag: "v1", size: 16)
            XCTAssertNil(MediaRanges(source, speculative: true, trace: { _ in }))
        }
    }
}

/// An SDK completion can outlive the playback request that joined it.
private actor HeldSDK {
    var callback: CheckedContinuation<Void, Never>?
    func hold(_ ready: XCTestExpectation) async {
        await withCheckedContinuation { callback = $0; ready.fulfill() }
    }
    func release() { callback?.resume(); callback = nil }
}

extension PlaybackTests {
    func testReplacementWhileOldTokenAcquisitionIsHeld() async throws {
        let hold = HeldSDK()
        let first = expectation(description: "First silent lookup held by SDK")
        let second = expectation(description: "Replacement admitted before old SDK callback")
        let capture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let player = NativePlayback(captureURL: capture) { _, item, _, _ in
            if item == "first" { await hold.hold(first) }
            else { second.fulfill() }
            return .failure(.forbidden)
        }
        _ = try player.start(tracks: [.init(driveId: "drive", itemId: "first")], delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        await fulfillment(of: [first], timeout: 5)
        _ = try player.start(tracks: [.init(driveId: "drive", itemId: "second")], delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        await fulfillment(of: [second], timeout: 3)
        await hold.release()
        try await player.stopAndDrain()
    }

    #if DEBUG
    /// A denied successor must allow the audible pinned recording to finish.
    /// Compare both ends of the generated outgoing tone with its independent local decode.
    func testUnavailableSuccessorFinishesAudibleRecording() async throws {
        let tone = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "ScaleTone", withExtension: "mp3"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try PlaybackStore(root: root, home: "listener", drive: "d")
        let track = IndexedTrack(driveId: "d", itemId: "tone")
        let missing = IndexedTrack(driveId: "d", itemId: "missing")
        try FileManager.default.createDirectory(at: store.pinDirectory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: tone, to: store.pinURL(track.fileKey))
        let capture = root.appendingPathComponent("capture.caf")
        let player = NativePlayback(captureURL: capture) { _,_,_,_ in return .failure(.forbidden) }
        try player.restoreIfNeeded(from: store)
        _ = try player.start(tracks: [track, missing], delaySeconds: 0, nearEnd: true, forceRefresh: false).get()
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        let deniedStatus = "OneDrive denied access to this recording"
        while player.status != deniedStatus && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.status, deniedStatus)
        func audibleFrames(_ url: URL) throws -> Int {
            let file = try AVAudioFile(forReading: url)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length)))
            try file.read(into: pcm)
            let samples = try XCTUnwrap(pcm.floatChannelData)[0]
            let indices = 0..<Int(pcm.frameLength)
            let start = try XCTUnwrap(indices.first { abs(samples[$0]) > 0.0002 })
            let end = try XCTUnwrap(indices.last { abs(samples[$0]) > 0.0002 })
            return end-start
        }
        let denied = try audibleFrames(capture)
        _ = try player.start(tracks: [track], delaySeconds: 0, nearEnd: true, forceRefresh: false).get()
        let referenceDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !player.status.hasPrefix("Finished") && ContinuousClock.now < referenceDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(player.status.hasPrefix("Finished"), player.status)
        let reference = try audibleFrames(capture)
        // iOS batches the tap at its own quantum. Compare with a complete take through that same tap.
        XCTAssertEqual(Double(denied), Double(reference), accuracy: 1)
        XCTAssertEqual(Double(reference), Double(try audibleFrames(tone)), accuracy: 1)
        try await player.stopAndDrain()
    }
    #endif
}

extension PlaybackTests {
    /// Three offline fixture files let the real decoder and render clock cross joins without Graph or a page.
    private func liveQueue(timer: Duration = .seconds(900)) throws -> (NativePlayback, [IndexedTrack]) {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "AudibleTail", withExtension: "mp3"))
        let bytes = try Data(contentsOf: url)
        let media = MediaLocation(url: URL(string: "https://audio.test/queue")!, etag: "v1", size: Int64(bytes.count))
        let pool = MediaPool()
        let tracks = ["A", "B", "C"].map { IndexedTrack(driveId: "d", itemId: $0, path: ["Music", "List", $0], key: $0, sourceRootKey: "d") }
        for t in tracks { pool.store(bytes, for: .init(drive: "d", item: t.itemId, version: "v1", size: media.size), at: 0) }
        return (NativePlayback(pool: pool, timerInterval: { _ in timer }) { _, _, _, _ in .success(media) }, tracks)
    }

    private func waitFor(_ player: NativePlayback, _ matches: ([String: Any]) -> Bool) async throws -> [String: Any] {
        let end = ContinuousClock.now + .seconds(6)
        while .now < end {
            let sample = player.snapshot
            if matches(sample) { return sample }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out at \(player.snapshot)")
        throw NSError(domain: "Missing playback transition", code: 1)
    }

    /// A streamed cover, a pinned cover, and an untagged successor exercise the
    /// same publish callbacks used when WebKit is suspended across a gapless join.
    @MainActor func testSystemArtworkFollowsAudibleRecording() async throws {
        let bundle = Bundle(for: Self.self)
        let tag = try Data(contentsOf: XCTUnwrap(bundle.url(forResource: "FrontAndBackCovers", withExtension: "id3")))
        let tone = try Data(contentsOf: XCTUnwrap(bundle.url(forResource: "AudibleTail", withExtension: "mp3")))
        let tagged = tag + tone.dropFirst(44)
        let pool = MediaPool()
        let media = MediaLocation(url: URL(string: "https://audio.test/cover")!, etag: "v1", size: Int64(tagged.count))
        pool.store(tagged, for: .init(drive: "d", item: "stream", version: "v1", size: media.size), at: 0)
        let tracks = ["stream", "pin", "plain"].map { IndexedTrack(driveId: "d", itemId: $0, path: [$0], key: $0, sourceRootKey: "d") }
        let player = NativePlayback(pool: pool) { _, item, _, _ in
            guard item == "stream" else { XCTFail("Unexpected network lookup for pinned artwork"); return .failure(.unavailable) }
            return .success(media)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try PlaybackStore(root: root, home: "covers", drive: "d")
        try FileManager.default.createDirectory(at: store.pinDirectory, withIntermediateDirectories: true)
        try tagged.write(to: store.pinURL(tracks[1].fileKey))
        try tone.write(to: store.pinURL(tracks[2].fileKey))
        try player.restoreIfNeeded(from: store)
        let controls = SystemPlayback(player: player) {}
        player.onChange = { if !$0 { controls.publishNowPlaying() } }
        defer { player.onChange = nil; player.stop(); controls.publishNowPlaying() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        let center = MPNowPlayingInfoCenter.default()
        let icon = try XCTUnwrap(NowPlayingArtwork.icon)
        for track in tracks {
            let bounds = track.itemId == "plain" ? icon.bounds : CGRect(x: 0, y: 0, width: 40, height: 24)
            _ = try await waitFor(player) { sample in
                let info = center.nowPlayingInfo
                let cover = info?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork
                return sample["key"] as? String == track.itemId && info?[MPMediaItemPropertyTitle] as? String == track.itemId && cover?.bounds == bounds
            }
            let cover = try XCTUnwrap(center.nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
            let compact = CGSize(width: bounds.width / 2, height: bounds.height / 2)
            XCTAssertEqual(cover.image(at: compact)?.size, compact)
        }
        try await player.stopAndDrain()
        controls.publishNowPlaying()
        XCTAssertNil(center.nowPlayingInfo)
    }

    /// A real decoder must retain its render position through system deactivation, even
    /// after its graph and the suspended web UI have both disappeared.
    @MainActor func testSystemInterruptionAndRemoteControls() async throws {
        let (player, tracks) = try liveQueue()
        let controls = SystemPlayback(player: player) {}
        defer { player.stop(); controls.publishNowPlaying() }
        var library = tracks
        library[0].album = "Comedy"
        _ = try player.start(tracks: library, delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        let playing = try await waitFor(player) { ($0["position"] as? Double ?? 0) >= 0.25 }
        let original = try XCTUnwrap(playing["item"] as? String)
        XCTAssertEqual(AVAudioSession.sharedInstance().mode, .spokenAudio)
        XCTAssertEqual(AVAudioSession.sharedInstance().routeSharingPolicy, .longFormAudio)
        controls.publishNowPlaying()
        let commands = MPRemoteCommandCenter.shared()
        XCTAssertFalse(commands.previousTrackCommand.isEnabled)
        XCTAssertTrue(commands.nextTrackCommand.isEnabled)
        let center = MPNowPlayingInfoCenter.default()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyAlbumTitle] as? String, "Comedy")
        player.handleOutputChange(.interruption(mayResume: true))
        controls.publishNowPlaying()
        let position = try XCTUnwrap(player.snapshot["position"] as? Double)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, position)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(player.snapshot["position"] as? Double, position)
        try player.finishInterruption(shouldResume: true)
        let resumed = try await waitFor(player) { $0["state"] as? String == "playing" }
        XCTAssertEqual(resumed["item"] as? String, original)
        XCTAssertEqual(try XCTUnwrap(resumed["position"] as? Double), position, accuracy: 0.15)
        XCTAssertTrue(try player.applyRemote("next"))
        let next = try await waitFor(player) { $0["state"] as? String == "playing" && $0["key"] as? String == "B" }
        controls.publishNowPlaying()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "B")
        XCTAssertTrue(commands.previousTrackCommand.isEnabled)
        XCTAssertFalse(try player.applyRemote("seek", seconds: 1, displayedItem: original))
        XCTAssertTrue(try player.applyRemote("seek", seconds: 0.5, displayedItem: next["item"] as? String))
        XCTAssertTrue(try player.applyRemote("previous"))
        _ = try await waitFor(player) { $0["state"] as? String == "playing" && $0["key"] as? String == "A" }
        print("System controls resumed the original occurrence at \(position)s")
    }

    func testInterruptionRecommendationRespectsLaterIntent() async throws {
        let (player, tracks) = try liveQueue()
        defer { player.stop() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        for outcome in ["decline", "pause", "disconnect", "toggle", "prepaused"] {
            XCTAssertTrue(try player.applyRemote("play"))
            _ = try await waitFor(player) { $0["state"] as? String == "playing" }
            if outcome == "prepaused" { XCTAssertTrue(try player.applyRemote("pause")) }
            player.handleOutputChange(.interruption(mayResume: true))
            if outcome == "pause" || outcome == "toggle" { XCTAssertTrue(try player.applyRemote(outcome)) }
            if outcome == "disconnect" { player.handleOutputChange(.routeDisconnected) }
            try player.finishInterruption(shouldResume: outcome != "decline")
            try player.finishInterruption(shouldResume: true) // Duplicate/late recommendation.
            XCTAssertEqual(player.snapshot["state"] as? String, "paused", outcome)
        }
        player.stop()
        try player.finishInterruption(shouldResume: true)
        XCTAssertNil(player.snapshot["item"])
    }

    #if DEBUG
    func testStoppedHardwareGraphRetainsItsPlayheadWithoutAPage() async throws {
        let (player, tracks) = try liveQueue()
        defer { player.stop() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        let first = try await waitFor(player) { $0["state"] as? String == "playing" }
        let graph = try XCTUnwrap(player.engineForTesting)
        try await Task.sleep(for: .milliseconds(1150)) // No snapshot while the graph renders.
        graph.stop()
        graph.reset()
        XCTAssertTrue(player.handleOutputChange(.configuration(graph)))
        let resumed = try await waitFor(player) { $0["state"] as? String == "playing" }
        XCTAssertEqual(resumed["item"] as? String, first["item"] as? String)
        XCTAssertGreaterThan(try XCTUnwrap(resumed["position"] as? Double), 0.55)
        XCTAssertFalse(player.handleOutputChange(.configuration(graph))) // Notification from the old engine.
    }
    #endif

    func testNavigationCannotExtendSleepDeadline() async throws {
        let (player, tracks) = try liveQueue(timer: .milliseconds(600))
        defer { player.stop() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false, initialMode: .timer).get()
        _ = try await waitFor(player) { $0["state"] as? String == "playing" }
        player.handleOutputChange(.interruption(mayResume: true))
        try player.changeTimer("45m")
        try await Task.sleep(for: .milliseconds(650))
        try player.finishInterruption(shouldResume: true)
        XCTAssertEqual(player.snapshot["state"] as? String, "paused")
        XCTAssertEqual(player.snapshot["naturalStopID"] as? Int, 0, "An already interrupted run does not stop again at the deadline")
    }

    func testRemovedCurrentFinishesThenUsesSurvivingFormerNeighbor() async throws {
        let (player, tracks) = try liveQueue()
        defer { player.stop() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        let a = try await waitFor(player) { $0["state"] as? String == "playing" }
        let session = try XCTUnwrap(a["session"] as? String)
        player.revise(session: session, revision: 1, folder: ["Music", "List"], tracks: [tracks[2], tracks[1]])
        XCTAssertEqual(player.snapshot["key"] as? String, "A")
        XCTAssertNil(player.snapshot["path"])
        XCTAssertEqual(player.snapshot["item"] as? String, a["item"] as? String)
        player.revise(session: session, revision: 2, folder: ["Music", "List"], tracks: [tracks[2]])
        player.revise(session: session, revision: 1, folder: [], tracks: tracks)
        _ = try await waitFor(player) { $0["key"] as? String == "C" && $0["state"] as? String == "playing" }
        XCTAssertEqual(player.snapshot["path"] as? [String], tracks[2].path)
        XCTAssertTrue(try player.updateAccess(base: 0, connected: [], denied: ["d"]))
        XCTAssertNil(player.snapshot["item"])
        guard case .failure(.forbidden) = player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false)
        else { return XCTFail("A denied root must remain blocked") }
    }

    /// Cancelling manual-only preparation at natural EOF must leave Next usable.
    func testManualOnlyPreparationRetiresAtNaturalEnd() async throws {
        let (player, tracks) = try liveQueue()
        defer { player.stop() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false, initialMode: .one).get()
        let playing = try await waitFor(player) { $0["state"] as? String == "playing" }
        let item = try XCTUnwrap(playing["item"] as? String)
        let duration = try XCTUnwrap(playing["duration"] as? Double)
        try player.apply("seek", item: item, seconds: duration - 0.4)
        let ended = try await waitFor(player) { $0["state"] as? String == "ended" }
        XCTAssertEqual(ended["item"] as? String, item)
        XCTAssertEqual(ended["naturalStopID"] as? Int, 1)
        try player.apply("next", item: item, seconds: nil)
        _ = try await waitFor(player) { $0["key"] as? String == "B" && $0["state"] as? String == "playing" }
    }

    func testNaturalAndManualBoundariesInEveryMode() async throws {
        let (player, tracks) = try liveQueue()
        defer { player.stop() }
        for mode in QueueMode.allCases {
            _ = try player.start(tracks: tracks, startIndex: mode == .repeat ? 2 : 0, delaySeconds: 0, nearEnd: false, forceRefresh: false,
                             timer: "end-of-track", initialMode: mode).get()
            let before = try await waitFor(player) { $0["state"] as? String == "playing" }
            XCTAssertEqual(before["advanced"] as? Bool, false)
            let item = try XCTUnwrap(before["item"] as? String)
            try player.apply("seek", item: item, seconds: 100)
            let next = player.snapshot
            XCTAssertEqual(next["mode"] as? String, mode.rawValue)
            switch mode {
            case .one, .timer:
                XCTAssertEqual(next["state"] as? String, "ended")
                try player.apply("next", item: item, seconds: nil)
                XCTAssertEqual(player.snapshot["key"] as? String, "B")
                XCTAssertEqual(player.snapshot["advanced"] as? Bool, true)
                try player.apply("previous", item: try XCTUnwrap(player.snapshot["item"] as? String), seconds: nil)
                XCTAssertEqual(player.snapshot["advanced"] as? Bool, false)
            case .repeat: XCTAssertEqual(next["key"] as? String, "A")
            case .all: XCTAssertEqual(next["key"] as? String, "B")
            case .shuffle: XCTAssertNotEqual(next["key"] as? String, "A")
            }
        }
        _ = try player.start(tracks: [tracks[0]], delaySeconds: 0, nearEnd: false, forceRefresh: false, initialMode: .repeat).get()
        let first = try XCTUnwrap(player.snapshot["item"] as? String)
        _ = try await waitFor(player) { $0["item"] as? String != first && $0["state"] as? String == "playing" }
        XCTAssertEqual(player.snapshot["advanced"] as? Bool, true)
        try player.apply("pause", item: first, seconds: nil)
        XCTAssertEqual(player.snapshot["state"] as? String, "playing")
    }

    func testSleepTimerPausesInPlaceAndRearmsOnPlay() async throws {
        let (player, tracks) = try liveQueue(timer: .milliseconds(500))
        defer { player.stop() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false, timer: "15m", initialMode: .timer).get()
        let first = try await waitFor(player) { $0["state"] as? String == "paused" }
        let time = try XCTUnwrap(first["position"] as? Double)
        XCTAssertGreaterThan(time, 0)
        XCTAssertEqual(first["naturalStopID"] as? Int, 1)
        let resume = try player.applyFromPage("play", item: try XCTUnwrap(first["item"] as? String), seconds: nil)
        XCTAssertEqual(try resume.get()?.naturalStopID, 1)
        let second = try await waitFor(player) { $0["state"] as? String == "paused" }
        XCTAssertGreaterThan(try XCTUnwrap(second["position"] as? Double), time)
        XCTAssertEqual(second["item"] as? String, first["item"] as? String)
        XCTAssertEqual(second["naturalStopID"] as? Int, 2)
    }
}

extension PlaybackTests {
    func testFencedEndResumesOnCommittedRevisionWithNoPage() async throws {
        let (player, tracks) = try liveQueue()
        defer { player.stop() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false).get()
        let a = try await waitFor(player) { $0["state"] as? String == "playing" }
        let session = try XCTUnwrap(a["session"] as? String)
        let item = try XCTUnwrap(a["item"] as? String)
        player.fence(session: session, revision: 1)
        try player.apply("pause", item: item, seconds: nil)
        try player.apply("play", item: item, seconds: nil)
        try player.apply("pause", item: "obsolete", seconds: nil)
        let ended = try await waitFor(player) { $0["state"] as? String == "ended" }
        XCTAssertEqual(ended["key"] as? String, "A")
        XCTAssertEqual(ended["fenced"] as? Bool, true)
        XCTAssertEqual(ended["naturalStopID"] as? Int, 0)
        player.revise(session: session, revision: 1, folder: [], tracks: [tracks[0], tracks[2]])
        _ = try await waitFor(player) { $0["key"] as? String == "C" && $0["state"] as? String == "playing" }
        XCTAssertEqual(player.snapshot["fenced"] as? Bool, false)
        XCTAssertEqual(player.snapshot["naturalStopID"] as? Int, 0)
    }

    func testPlayAdmissionSurvivesAdvanceAndReportsStopAfterRemoteResume() async throws {
        let (player, tracks) = try liveQueue()
        defer { player.stop() }
        let start = try XCTUnwrap(player.start(tracks: Array(tracks.prefix(2)), delaySeconds: 0, nearEnd: false,
            forceRefresh: false, initialMode: .all).get())
        let incoming = try await waitFor(player) { $0["key"] as? String == "B" && $0["state"] as? String == "playing" }
        XCTAssertEqual(incoming["session"] as? String, start.session)
        XCTAssertEqual(incoming["targetRevision"] as? Int, start.targetRevision)
        XCTAssertEqual(incoming["naturalStopID"] as? Int, start.naturalStopID)
        let ended = try await waitFor(player) { $0["state"] as? String == "ended" }
        XCTAssertEqual(ended["naturalStopID"] as? Int, start.naturalStopID + 1)
        XCTAssertTrue(try player.applyRemote("play"))
        let resumed = try await waitFor(player) { $0["state"] as? String == "playing" }
        XCTAssertEqual(resumed["session"] as? String, start.session)
        XCTAssertEqual(resumed["naturalStopID"] as? Int, start.naturalStopID + 1)

        // A fenced final held recording only counts as a stop when revision confirms no successor.
        let session = try XCTUnwrap(resumed["session"] as? String)
        player.fence(session: session, revision: 1)
        _ = try await waitFor(player) { $0["state"] as? String == "ended" }
        XCTAssertEqual(player.snapshot["naturalStopID"] as? Int, start.naturalStopID + 1)
        player.revise(session: session, revision: 1, folder: [], tracks: [])
        XCTAssertNil(player.snapshot["item"])
        XCTAssertEqual(player.snapshot["naturalStopID"] as? Int, start.naturalStopID + 2)
    }
}

extension PlaybackTests {
    /// Tear down the entire audio worker between reads. A stale five-second file cannot
    /// supply a different session's time, and a removed current song keeps its former Next.
    func testColdRestorePausedWithHeldNeighborAndGenerationFence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try PlaybackStore(root: root, home: "a", drive: "d")
        let (player, tracks) = try liveQueue()
        try player.restoreIfNeeded(from: store)
        let folder = ["Music", "fav:list"]
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false,
                         folder: folder, folderKey: "list", initialMode: .repeat, favorite: "list").get()
        let audible = try await waitFor(player) { $0["state"] as? String == "playing" }
        let first = try XCTUnwrap(audible["item"] as? String)
        try player.apply("pause", item: first, seconds: nil)
        try player.apply("seek", item: first, seconds: 1)
        try await player.waitForCheckpointWrites()
        let positionURL = store.directory.appendingPathComponent("position")
        let stale = try Data(contentsOf: positionURL)
        player.revise(session: player.sessionID, revision: 1, folder: folder, tracks: [tracks[2]], favorite: "list")
        try player.apply("seek", item: first, seconds: 0.5)
        try await player.waitForCheckpointWrites()
        await XCTAssertColdHeld(store, expected: 0.5)
        try stale.write(to: positionURL)
        await XCTAssertColdHeld(store, expected: 1)
        try Data("torn".utf8).write(to: positionURL)
        let restored = NativePlayback { _, _, _, _ in return .failure(.unavailable) }
        try restored.restoreIfNeeded(from: store)
        XCTAssertEqual(restored.snapshot["position"] as? Double, 1)
        try restored.apply("next", item: try XCTUnwrap(restored.snapshot["item"] as? String), seconds: nil)
        XCTAssertEqual(restored.snapshot["key"] as? String, "C")
        XCTAssertTrue(try restored.updateAccess(base: 0, connected: nil, denied: ["d"]))
        try await restored.waitForCheckpointWrites()
        let clean = NativePlayback { _, _, _, _ in return .failure(.unavailable) }
        try clean.restoreIfNeeded(from: store)
        XCTAssertNil(clean.snapshot["item"])
        guard case .failure(.forbidden) = clean.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false)
        else { return XCTFail("A denied root must remain blocked") }
        try await player.stopAndDrain()
        try await restored.stopAndDrain()
    }

    private func XCTAssertColdHeld(_ store: PlaybackStore, expected: Double) async {
        let player = NativePlayback { _, _, _, _ in XCTFail("Cold restore opened media"); return .failure(.unavailable) }
        do {
            try player.restoreIfNeeded(from: store)
            let sample = player.snapshot
            XCTAssertEqual(sample["key"] as? String, "A")
            XCTAssertEqual(sample["folder"] as? [String], ["Music", "fav:list"])
            XCTAssertNil(sample["path"])
            XCTAssertEqual(sample["state"] as? String, "paused")
            XCTAssertEqual(sample["mode"] as? String, "repeat")
            XCTAssertEqual(sample["position"] as? Double, expected)
            try await player.stopAndDrain()
        } catch { XCTFail("Cold restore failed: \(error)") }
    }

    /// A listener can revoke an audible share, kill the process and reconnect it later.
    /// A stale grant, denial, queue upload or old membership projection cannot cross that boundary.
    func testSourceAccessRevisionPersistsAndFencesStaleGrants() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try PlaybackStore(root: root, home: "account", drive: "d")
        let share = "share:reader"
        // Upgrade an actual build-29 access record, which carried no revision.
        try store.save(["connected": [share], "denied": [String]()], "access")
        let (player, tracks) = try liveQueue()
        var book = tracks[0]
        book.sourceRootKey = share
        func start(_ player: NativePlayback) throws {
            _ = try player.start(tracks: [book], delaySeconds: 0, nearEnd: false, forceRefresh: false,
                             folder: ["Music",share], folderKey: "book").get()
        }
        try player.restoreIfNeeded(from: store)
        try start(player)
        _ = try await waitFor(player) { $0["state"] as? String == "playing" }
        // Make only the access file unwritable. The output still stops immediately, but
        // no writer can see a committed revision until the complete access record is durable.
        let accessFile = store.directory.appendingPathComponent("access")
        try FileManager.default.removeItem(at: accessFile)
        try FileManager.default.createDirectory(at: accessFile, withIntermediateDirectories: false)
        XCTAssertThrowsError(try player.updateAccess(base: 0, connected: [], denied: []))
        XCTAssertNil(player.snapshot["item"])
        XCTAssertEqual(player.snapshot["accessRevision"] as? Int, 0)
        try FileManager.default.removeItem(at: accessFile)
        XCTAssertFalse(try player.updateAccess(base: 0, connected: [], denied: []), "Completing the pending denial invalidates the replay's old base")
        XCTAssertFalse(try player.updateAccess(base: 0, connected: [share], denied: [], allowed: [share]))
        try await player.waitForCheckpointWrites()
        try await player.stopAndDrain()

        let (restored, _) = try liveQueue()
        try restored.restoreIfNeeded(from: store)
        XCTAssertEqual(restored.snapshot["accessRevision"] as? Int, 1)
        XCTAssertNil(restored.snapshot["denied"], "Ordinary clock samples stay small")
        XCTAssertEqual(restored.snapshot(lookups: nil, includeDenied: true)["denied"] as? [String], [share])
        XCTAssertTrue(try restored.updateAccess(base: 1, connected: [share], denied: []))
        XCTAssertThrowsError(try start(restored), "A stale membership list cannot restore a grant")
        XCTAssertTrue(try restored.updateAccess(base: 2, connected: nil, denied: [], allowed: [share]))
        XCTAssertNil(restored.snapshot["item"], "Re-admitting the source must not resume it")
        XCTAssertFalse(try restored.updateAccess(base: 2, connected: nil, denied: [share]))
        try start(restored)
        _ = try await waitFor(restored) { $0["state"] as? String == "playing" }
        XCTAssertTrue(try restored.updateAccess(base: 3, connected: nil, denied: [], allowed: [share]))
        XCTAssertFalse(try restored.updateAccess(base: 3, connected: nil, denied: [share]), "Identical fresh proof supersedes an older result")
        let session = restored.sessionID
        XCTAssertTrue(try restored.updateAccess(base: 4, connected: nil, denied: [share]))
        restored.revise(session: session, revision: 1, folder: ["Music",share], tracks: [book])
        XCTAssertNil(restored.snapshot["item"])
        XCTAssertThrowsError(try start(restored))
        try await restored.stopAndDrain()
    }

    func testPrivateSpotRemapsRowsAndHonorsSelectionShuffleAndAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try PlaybackStore(root: root, home: "account", drive: "d")
        let (player, source) = try liveQueue()
        try player.restoreIfNeeded(from: store)
        let folder = ["Music", "fav:list"]
        let tracks = source.enumerated().map { i, track in
            var item = track
            item.path = folder + ["m:\(i)"]
            return item
        }
        func start(_ queue: [IndexedTrack], _ mode: QueueMode? = nil, selected: Bool = false) throws {
            _ = try player.start(tracks: queue, delaySeconds: 0, nearEnd: false, forceRefresh: false, folder: folder,
                             folderKey: "list", selected: selected, initialMode: mode, favorite: "list").get()
        }
        let legacy = FavoriteSpot(folder: folder, folderKey: "list", path: tracks[1].path!, key: "B", seconds: 0.8)
        try player.importSpot(legacy, favorite: "list")
        var moved = tracks[1]
        moved.path = tracks[0].path
        try start([tracks[2], moved])
        XCTAssertEqual(player.snapshot["key"] as? String, "B")
        XCTAssertEqual(player.snapshot["path"] as? [String], moved.path)
        XCTAssertEqual(player.snapshot["position"] as? Double, 0.8)
        let playing = try await waitFor(player) { $0["state"] as? String == "playing" }
        try player.apply("pause", item: try XCTUnwrap(playing["item"] as? String), seconds: nil)
        try player.apply("seek", item: try XCTUnwrap(playing["item"] as? String), seconds: 1.3)
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false, folder: ["Music","d"], folderKey: "d").get()
        try player.importSpot(legacy, favorite: "list")
        try start(tracks)
        XCTAssertEqual(player.snapshot["key"] as? String, "B")
        XCTAssertEqual(player.snapshot["position"] as? Double, 1.3)
        // A private folder with no preference inherits Shuffle and ignores the saved 1.3s.
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false,
                         folder: ["Music","d"], folderKey: "d", initialMode: .shuffle).get()
        try start([tracks[1]])
        XCTAssertEqual(player.snapshot["mode"] as? String, "shuffle")
        XCTAssertEqual(player.snapshot["position"] as? Double, 0)
        try start([tracks[0], tracks[2]], .all)
        XCTAssertEqual(player.snapshot["key"] as? String, "A")
        XCTAssertEqual(player.snapshot["position"] as? Double, 0)
        try start([tracks[2], tracks[0]], selected: true)
        XCTAssertEqual(player.snapshot["key"] as? String, "C")
        try start(tracks, .shuffle)
        XCTAssertEqual(player.snapshot["mode"] as? String, "shuffle")
        XCTAssertEqual(player.snapshot["position"] as? Double, 0)
        try await player.waitForCheckpointWrites()
        let other = try PlaybackStore(root: root, home: "other", drive: "d")
        let isolated = NativePlayback { _, _, _, _ in return .failure(.unavailable) }
        try isolated.restoreIfNeeded(from: other)
        XCTAssertNil(isolated.snapshot["item"])
        XCTAssertNil(try other.read(FavoriteSpot.self, other.bookmarkFile("list")))
        try await player.stopAndDrain()
    }
}

extension PlaybackTests {
    func testColdRestoreKeepsChosenNextShufflePass() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try PlaybackStore(root: root, home: "a", drive: "d")
        let (first, tracks) = try liveQueue()
        try first.restoreIfNeeded(from: store)
        _ = try first.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false,
                        folder: ["Music", "d"], folderKey: "album", selected: false, initialMode: .shuffle).get()
        func next(_ player: NativePlayback) throws {
            try player.apply("next", item: XCTUnwrap(player.snapshot["item"] as? String), seconds: nil)
        }
        try next(first)
        try next(first)
        try first.apply("pause", item: XCTUnwrap(first.snapshot["item"] as? String), seconds: nil)
        try await first.waitForCheckpointWrites()
        let secondStore = try PlaybackStore(root: root.appendingPathComponent("second"), home: "a", drive: "d")
        for file in try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil) {
            try FileManager.default.copyItem(at: file, to: secondStore.directory.appendingPathComponent(file.lastPathComponent))
        }
        let (second, _) = try liveQueue()
        try second.restoreIfNeeded(from: secondStore)
        XCTAssertEqual(second.snapshot["state"] as? String, "paused")
        XCTAssertEqual(second.snapshot["mode"] as? String, "shuffle")
        for _ in tracks {
            try next(first)
            try next(second)
            XCTAssertEqual(first.snapshot["key"] as? String, second.snapshot["key"] as? String)
        }
        try await first.stopAndDrain()
        try await second.stopAndDrain()
    }

    /// No page subscribes, and no control is pressed between Play and reading the checkpoint.
    func testPeriodicCheckpointAdvancesWithoutRewritingQueue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try PlaybackStore(root: root, home: "a", drive: "d")
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "ScaleTone", withExtension: "mp3"))
        let data = try Data(contentsOf: url)
        let pool = MediaPool()
        let file = MediaPool.File(drive: "d", item: "a", version: "v", size: Int64(data.count))
        for offset in stride(from: 0, to: data.count, by: MediaRanges.block) {
            pool.store(data.subdata(in: offset..<min(offset + MediaRanges.block, data.count)), for: file, at: Int64(offset))
        }
        let media = MediaLocation(url: URL(string: "https://audio.test/checkpoint")!, etag: "v", size: file.size)
        let player = NativePlayback(pool: pool) { _, _, _, _ in .success(media) }
        try player.restoreIfNeeded(from: store)
        let folder = ["Music", "fav:reader"]
        let track = IndexedTrack(driveId: "d", itemId: "a", path: folder + ["a"], key: "a")
        _ = try player.start(tracks: [track], delaySeconds: 0, nearEnd: false, forceRefresh: false, folder: folder,
                         folderKey: "folder", initialMode: .one, favorite: "reader").get()
        try await player.waitForCheckpointWrites()
        let queue = store.directory.appendingPathComponent("queue")
        let structure = try Data(contentsOf: queue)
        let end = ContinuousClock.now + .seconds(8)
        var position = 0.0
        while position < 3 && ContinuousClock.now < end {
            position = try store.read(FavoriteSpot.self, store.bookmarkFile("reader"))?.seconds ?? 0
            if position < 3 { try await Task.sleep(for: .milliseconds(100)) }
        }
        XCTAssertGreaterThan(position, 3)
        XCTAssertEqual(try Data(contentsOf: queue), structure)
        print("Detached checkpoint at \(position)s; structural record \(structure.count) bytes")
        try await player.stopAndDrain()
    }
}

#if DEBUG
extension PlaybackTests {
    /// All five changes, including an already prepared join and both timer policies,
    /// must leave the decoder on the same graph. An item ID alone survives a seek.
    func testCycleModesDuringPlayback() async throws {
        let (player, tracks) = try liveQueue()
        defer { player.stop() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false, initialMode: .one).get()
        let first = try await waitFor(player) { ($0["position"] as? Double ?? 0) > 0.1 }
        let item = try XCTUnwrap(first["item"] as? String)
        let graph = try XCTUnwrap(player.engineForTesting)
        for setting in ["30m", "end-of-track"] {
            try player.changeTimer(setting)
            for mode in QueueMode.allCases {
                XCTAssertTrue(try player.apply("cycleMode", item: item, seconds: nil))
                let sample = player.snapshot
                XCTAssertEqual(sample["mode"] as? String, mode.following.rawValue)
                XCTAssertEqual(sample["item"] as? String, item)
                XCTAssertEqual(sample["state"] as? String, "playing")
                XCTAssertTrue(graph === player.engineForTesting)
            }
        }
        let ended = try await waitFor(player) { $0["state"] as? String == "ended" }
        XCTAssertEqual(ended["item"] as? String, item)
        XCTAssertEqual(ended["naturalStopID"] as? Int, 1)
        XCTAssertTrue(try player.apply("next", item: item, seconds: nil))
        _ = try await waitFor(player) { $0["key"] as? String == "B" && $0["state"] as? String == "playing" }
    }

    /// With a held network lookup, the listener can still stop at A's end.
    /// Neither the worker nor its eventual failure owns the new mode.
    func testWithdrawWaitingSuccessor() async throws {
        let hold = HeldSDK()
        let held = expectation(description: "B waiting on metadata")
        let pool = MediaPool()
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "AudibleTail", withExtension: "mp3")))
        let media = MediaLocation(url: URL(string: "https://audio.test/a")!, etag: "v1", size: Int64(bytes.count))
        pool.store(bytes, for: .init(drive: "d", item: "A", version: "v1", size: media.size), at: 0)
        let player = NativePlayback(pool: pool) { _, item, _, _ in
            if item == "A" { return .success(media) }
            await hold.hold(held)
            return .failure(.missingRecording)
        }
        defer { player.stop() }
        let tracks = ["A","B"].map { IndexedTrack(driveId: "d", itemId: $0, path: [$0], key: $0) }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false, initialMode: .shuffle).get()
        await fulfillment(of: [held], timeout: 3)
        let waiting = try await waitFor(player) { $0["state"] as? String == "buffering" && ($0["position"] as? Double ?? 0) > 1 }
        let item = try XCTUnwrap(waiting["item"] as? String)
        XCTAssertTrue(try player.apply("cycleMode", item: item, seconds: nil))
        let ended = try await waitFor(player) { $0["state"] as? String == "ended" }
        await hold.release()
        XCTAssertEqual(ended["item"] as? String, item)
        XCTAssertEqual(ended["mode"] as? String, "one")
        XCTAssertEqual(ended["naturalStopID"] as? Int, 1)
        try await player.stopAndDrain()
    }

    func testChangeModeDuringFence() async throws {
        let (player, tracks) = try liveQueue()
        defer { player.stop() }
        for mode in [QueueMode.one, .shuffle] {
            _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false, initialMode: mode).get()
            let a = try await waitFor(player) { $0["state"] as? String == "playing" }
            let session = try XCTUnwrap(a["session"] as? String)
            player.fence(session: session, revision: 1)
            XCTAssertTrue(try player.apply("cycleMode", item: XCTUnwrap(a["item"] as? String), seconds: nil))
            let ended = try await waitFor(player) { $0["state"] as? String == "ended" }
            let count = try XCTUnwrap(ended["naturalStopID"] as? Int)
            player.revise(session: session, revision: 1, folder: [], tracks: tracks)
            if mode == .one {
                _ = try await waitFor(player) { $0["key"] as? String == "B" && $0["state"] as? String == "playing" }
            } else {
                XCTAssertEqual(player.snapshot["state"] as? String, "ended")
                XCTAssertEqual(player.snapshot["naturalStopID"] as? Int, count + 1)
            }
        }
    }

    /// Compare the entire audible interval of A, from first attack through the
    /// unmodified tail. The second pass starts with a prepared automatic B.
    func testModeCyclePreservesRecordedAudioThroughDrain() async throws {
        let capture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: capture) }
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "AudibleTail", withExtension: "mp3")))
        let media = MediaLocation(url: URL(string: "https://audio.test/tone")!, etag: "v", size: Int64(bytes.count))
        let pool = MediaPool()
        let tracks = ["A", "B"].map { IndexedTrack(driveId: "d", itemId: $0, path: [$0], key: $0) }
        for t in tracks { pool.store(bytes, for: .init(drive: "d", item: t.itemId, version: "v", size: media.size), at: 0) }
        let player = NativePlayback(captureURL: capture, pool: pool) { _, _, _, _ in .success(media) }
        defer { player.stop() }
        func take(edit: Bool) async throws -> [Float] {
            _ = try player.start(tracks: edit ? tracks : [tracks[0]], delaySeconds: 0, nearEnd: true,
                                 forceRefresh: false, initialMode: .all).get()
            let started = try await waitFor(player) { ($0["position"] as? Double ?? 0) >= 0.15 }
            let graph = try XCTUnwrap(player.engineForTesting)
            let item = try XCTUnwrap(started["item"] as? String)
            if edit {
                for step in 1...8 {
                    _ = try await waitFor(player) { ($0["position"] as? Double ?? 0) >= Double(step) * 0.21 }
                    XCTAssertTrue(try player.apply("cycleMode", item: item, seconds: nil))
                    XCTAssertTrue(graph === player.engineForTesting)
                }
                XCTAssertEqual(player.snapshot["mode"] as? String, "one")
            }
            let ended = try await waitFor(player) { $0["state"] as? String == "ended" }
            XCTAssertEqual(ended["item"] as? String, item)
            let session = try XCTUnwrap(ended["session"] as? String)
            player.fence(session: session, revision: 1)
            if edit { XCTAssertTrue(try player.apply("cycleMode", item: item, seconds: nil)) }
            player.revise(session: session, revision: 1, folder: [], tracks: tracks)
            XCTAssertEqual(player.snapshot["state"] as? String, "ended")
            XCTAssertEqual(player.snapshot["naturalStopID"] as? Int, ended["naturalStopID"] as? Int)
            let limit = ContinuousClock.now + .seconds(5)
            while graph.isRunning && .now < limit { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(graph.isRunning)
            // stopAndDrain removes the capture. Read only after the tap has detached.
            let file = try AVAudioFile(forReading: capture)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length)))
            try file.read(into: pcm)
            let samples = UnsafeBufferPointer(start: try XCTUnwrap(pcm.floatChannelData)[0], count: Int(pcm.frameLength))
            let start = try XCTUnwrap(samples.firstIndex { abs($0) > 0.0002 })
            let end = try XCTUnwrap(samples.lastIndex { abs($0) > 0.0002 })
            return Array(samples[start...end])
        }
        let reference = try await take(edit: false)
        let changed = try await take(edit: true)
        XCTAssertGreaterThan(reference.count, 88000)
        XCTAssertEqual(changed.count, reference.count)
        XCTAssertTrue(changed.elementsEqual(reference))
        print("Mode cycle compared \(changed.count) frames through the original tail")
    }

    /// At a deferred end there may be no live output graph. Replacing the old
    /// timer still must not reauthorize advancement after expiry or disconnect.
    func testDeferredEndCannotRegainPermissionOnModeChange() async throws {
        for event in ["expire", "disconnect", "pause"] {
            let (player, tracks) = try liveQueue(timer: .milliseconds(350))
            defer { player.stop() }
            _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false, initialMode: .one).get()
            let first = try await waitFor(player) { $0["state"] as? String == "playing" }
            let session = try XCTUnwrap(first["session"] as? String)
            let item = try XCTUnwrap(first["item"] as? String)
            player.fence(session: session, revision: 1)
            _ = try await waitFor(player) { $0["state"] as? String == "ended" }
            XCTAssertTrue(try player.apply("cycleMode", item: item, seconds: nil))
            switch event {
            case "expire": try await Task.sleep(for: .milliseconds(400))
            case "disconnect": player.handleOutputChange(.routeDisconnected)
            default: XCTAssertTrue(try player.applyRemote("pause"))
            }
            XCTAssertTrue(try player.apply("cycleMode", item: item, seconds: nil))
            player.revise(session: session, revision: 1, folder: [], tracks: tracks)
            XCTAssertEqual(player.snapshot["state"] as? String, "ended", event)
            XCTAssertEqual(player.snapshot["naturalStopID"] as? Int, 1, event)
        }
    }

    func testFencedEndTimerStartsAndInterruptionCannotExtendIt() async throws {
        let (player, tracks) = try liveQueue(timer: .milliseconds(600))
        defer { player.stop() }
        _ = try player.start(tracks: tracks, delaySeconds: 0, nearEnd: false, forceRefresh: false, initialMode: .one).get()
        let first = try await waitFor(player) { $0["state"] as? String == "playing" }
        let session = try XCTUnwrap(first["session"] as? String)
        player.fence(session: session, revision: 1)
        _ = try await waitFor(player) { $0["state"] as? String == "ended" }
        XCTAssertTrue(try player.apply("cycleMode", item: XCTUnwrap(first["item"] as? String), seconds: nil))
        player.revise(session: session, revision: 1, folder: [], tracks: tracks)
        let second = try await waitFor(player) { $0["key"] as? String == "B" && $0["state"] as? String == "playing" }
        let item = try XCTUnwrap(second["item"] as? String)
        player.handleOutputChange(.interruption(mayResume: true))
        for _ in QueueMode.allCases { XCTAssertTrue(try player.apply("cycleMode", item: item, seconds: nil)) }
        try await Task.sleep(for: .milliseconds(650))
        try player.finishInterruption(shouldResume: true)
        XCTAssertEqual(player.snapshot["state"] as? String, "paused")
        XCTAssertEqual(player.snapshot["naturalStopID"] as? Int, 0)
    }
}
#endif
