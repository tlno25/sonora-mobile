import Foundation
import XCTest
@testable import SonoraMobile

final class CoreTests: XCTestCase {
    func testUpstreamLibrarySchema() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertFalse(mobileCoreVersion().isEmpty)
        XCTAssertEqual(try initializeLibrary(directory: directory.path), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("state.sqlite").path))
        XCTAssertEqual(try initializeLibrary(directory: directory.path), 1)
    }

    func testImportRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.wav")
        try Data("test".utf8).write(to: source)
        let first = try importLocalTrack(directory: directory.path, source: source.path, name: "Song.wav")
        let second = try importLocalTrack(directory: directory.path, source: source.path, name: "Song.wav")
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(try listLocalTracks(directory: directory.path).count, 2)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: first.path)), Data("test".utf8))
    }

    func testPlaylistRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.wav")
        try Data("test".utf8).write(to: source)
        let first = try importLocalTrack(directory: directory.path, source: source.path, name: "First.wav")
        let second = try importLocalTrack(directory: directory.path, source: source.path, name: "Second.wav")
        XCTAssertThrowsError(try createPlaylist(directory: directory.path, name: " "))
        let playlist = try createPlaylist(directory: directory.path, name: "Favorites")
        for track in [first, second, first] {
            try addPlaylistTrack(directory: directory.path, playlistId: playlist.id, trackId: track.id)
        }
        XCTAssertEqual(try listPlaylists(directory: directory.path).first?.trackIds, [first.id, second.id])
        try removePlaylistTrack(directory: directory.path, playlistId: playlist.id, trackId: first.id)
        XCTAssertEqual(try listPlaylists(directory: directory.path).first?.trackIds, [second.id])
        try deletePlaylist(directory: directory.path, playlistId: playlist.id)
        XCTAssertTrue(try listPlaylists(directory: directory.path).isEmpty)
        XCTAssertEqual(try listLocalTracks(directory: directory.path).count, 2)
    }

    func testImportedLyricsPersistAndDoNotReplaceAudio() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("song.wav")
        try Data("fixture".utf8).write(to: source)
        let track = try importLocalTrack(directory: directory.path, source: source.path, name: "song.wav")
        let lyrics = directory.appendingPathComponent("lyrics.lrc")
        try Data("[00:02.50]Later\n[00:01.00]Earlier\n[offset:100]".utf8).write(to: lyrics)
        try saveLocalLyrics(directory: directory.path, trackId: track.id, source: lyrics.path)
        let details = try localTrackDetails(directory: directory.path, trackId: track.id)
        XCTAssertEqual(details.synced.map(\.startMs), [900, 2400])
        XCTAssertEqual(details.synced.map(\.text), ["Earlier", "Later"])
        XCTAssertEqual(try listLocalTracks(directory: directory.path).first?.path, track.path)
    }

    func testPlaybackOrder() {
        XCTAssertEqual(QueueOrder.nextIndex(index: 2, count: 3, repeatMode: .off, automatic: true), nil)
        XCTAssertEqual(QueueOrder.nextIndex(index: 2, count: 3, repeatMode: .all, automatic: true), 0)
        XCTAssertEqual(QueueOrder.nextIndex(index: 1, count: 3, repeatMode: .one, automatic: true), 1)
        XCTAssertEqual(QueueOrder.nextIndex(index: 1, count: 3, repeatMode: .one, automatic: false), 2)
        let shuffled = QueueOrder.shuffled([0, 1, 2, 3, 4], selected: 2, preservePrefix: true)
        XCTAssertEqual(shuffled.1, 2)
        XCTAssertEqual(Array(shuffled.0.prefix(3)), [0, 1, 2])
        XCTAssertEqual(Set(shuffled.0), Set(0...4))
        let fresh = QueueOrder.shuffled([0, 1, 2], selected: 2, preservePrefix: false)
        XCTAssertEqual(fresh.1, 0)
        XCTAssertEqual(fresh.0.first, 2)
        XCTAssertEqual(Set(fresh.0), Set(0...2))
    }
}
