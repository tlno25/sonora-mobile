import Foundation
import XCTest
@testable import SonoraMobile

final class PlaybackSmokeTests: XCTestCase {
    private func makeWave(at url: URL) throws {
        let rate: UInt32 = 16_000
        let count = rate * 12
        let bytes = count * 2
        var data = Data()
        func word<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        word(36 + bytes)
        data.append(contentsOf: "WAVEfmt ".utf8)
        word(UInt32(16))
        word(UInt16(1))
        word(UInt16(1))
        word(rate)
        word(rate * 2)
        word(UInt16(2))
        word(UInt16(16))
        data.append(contentsOf: "data".utf8)
        word(bytes)
        for index in 0..<count {
            let sample = sin(2 * Double.pi * 440 * Double(index) / Double(rate))
            word(Int16(sample * 512))
        }
        try data.write(to: url)
    }

    @MainActor
    private func waitFor(_ description: String, timeout: TimeInterval = 15, condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw NSError(domain: "SonoraPlaybackSmoke", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out: " + description])
            }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
    }

    @MainActor
    func testNativePlaybackRestoresSeeksAndClears() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("tone.wav")
        try makeWave(at: source)
        let first = try importLocalTrack(directory: directory.path, source: source.path, name: "First.wav")
        let second = try importLocalTrack(directory: directory.path, source: source.path, name: "Second.wav")
        XCTAssertEqual(first.durationMs, 12_000)
        try savePlaybackSnapshot(directory: directory.path, snapshot: PlaybackSnapshot(
            trackIds: [first.id, second.id], shuffleOrder: [second.id, first.id],
            selectedId: second.id, positionMs: 2000, shuffle: true, repeatMode: 1))

        let library = Library()
        defer { library.stopAndClearQueue() }
        await library.load(directoryOverride: directory)
        XCTAssertEqual(library.current?.id, second.id)
        XCTAssertFalse(library.playing)
        XCTAssertTrue(library.shuffling)
        XCTAssertEqual(library.repeatMode, .all)
        XCTAssertEqual(library.queue.map(\.id), [second.id, first.id])
        try await waitFor("native restored seek") {
            !library.isSeekPending && abs(library.nativePlaybackPosition - 2) < 0.1
        }
        library.setPlaying(true)
        try await waitFor("native AVPlayer clock advances", timeout: 30) {
            library.update(seeking: false)
            return library.nativePlaybackPosition > 2.5
        }
        XCTAssertNil(library.failure)
        library.setPlaying(false)
        XCTAssertFalse(library.playing)
        library.position = 6
        library.seek()
        try await waitFor("native seek") {
            library.update(seeking: false)
            return !library.isSeekPending && abs(library.nativePlaybackPosition - 6) < 0.1
        }
        // Let an already-scheduled periodic checkpoint run too; it must not
        // regress the persisted position to the previous seek.
        try await waitFor("seek checkpoint") {
            guard let saved = try? loadPlaybackSnapshot(directory: directory.path) else { return false }
            return saved.selectedId == second.id && (5900...6100).contains(saved.positionMs)
        }
        try await Task.sleep(nanoseconds: 350_000_000)
        let checkpoint = try XCTUnwrap(loadPlaybackSnapshot(directory: directory.path))
        XCTAssertEqual(checkpoint.selectedId, second.id)
        XCTAssertTrue((5900...6100).contains(checkpoint.positionMs), "Persisted position: \(checkpoint.positionMs)")
        // Rapid scrub requests must settle at the newest target.
        library.position = 3
        library.seek()
        library.position = 8
        library.seek()
        try await waitFor("latest seek wins") {
            !library.isSeekPending && abs(library.nativePlaybackPosition - 8) < 0.1
        }
        try await waitFor("latest checkpoint wins") {
            guard let saved = try? loadPlaybackSnapshot(directory: directory.path) else { return false }
            return saved.selectedId == second.id && (7900...8100).contains(saved.positionMs)
        }
        library.next()
        try await waitFor("next track") {
            library.update(seeking: false)
            return library.current?.id == first.id && library.position > 0.2
        }
        library.stopAndClearQueue()
        XCTAssertFalse(library.playing)
        XCTAssertNil(library.current)
        try await waitFor("clear saved queue") {
            do { return try loadPlaybackSnapshot(directory: directory.path) == nil }
            catch { return false }
        }
    }
    @MainActor
    func testCommonCompressedAudioDecoders() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = Bundle(for: PlaybackSmokeTests.self)
        var tracks: [LocalTrack] = []
        for ext in ["mp3", "m4a", "flac"] {
            let source = try XCTUnwrap(bundle.url(forResource: "tone", withExtension: ext))
            let track = try importLocalTrack(directory: directory.path, source: source.path, name: "Codec.\(ext)")
            XCTAssertTrue((3800...4300).contains(track.durationMs), "\(ext) metadata duration")
            tracks.append(track)
        }
        let library = Library()
        defer { library.stopAndClearQueue() }
        await library.load(directoryOverride: directory)
        for track in tracks {
            library.play(track, in: [track])
            try await waitFor(track.title + " decoder", timeout: 30) {
                library.update(seeking: false)
                return library.current?.id == track.id && library.nativePlaybackPosition >= 0.2
            }
            XCTAssertNil(library.failure)
            library.stopAndClearQueue()
        }
        try await waitFor("clear codec snapshot") {
            do { return try loadPlaybackSnapshot(directory: directory.path) == nil }
            catch { return false }
        }
    }

}
