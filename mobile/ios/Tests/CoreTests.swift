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
}
