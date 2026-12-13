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

    func testPlaybackSnapshotPersistence() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.wav")
        try Data("fixture".utf8).write(to: source)
        let a = try importLocalTrack(directory: directory.path, source: source.path, name: "A.wav")
        let b = try importLocalTrack(directory: directory.path, source: source.path, name: "B.wav")
        let state = PlaybackSnapshot(trackIds: [a.id, b.id], shuffleOrder: [b.id, a.id],
            selectedId: b.id, positionMs: 12345, shuffle: true, repeatMode: 2)
        try savePlaybackSnapshot(directory: directory.path, snapshot: state)
        let restored = try XCTUnwrap(loadPlaybackSnapshot(directory: directory.path))
        XCTAssertEqual(restored.trackIds, [a.id, b.id])
        XCTAssertEqual(restored.shuffleOrder, [b.id, a.id])
        XCTAssertEqual(restored.selectedId, b.id)
        XCTAssertEqual(restored.positionMs, 12345)
        XCTAssertEqual(restored.repeatMode, 2)
        XCTAssertTrue(restored.shuffle)
        try FileManager.default.removeItem(at: URL(fileURLWithPath: b.path).deletingLastPathComponent())
        let repaired = try XCTUnwrap(loadPlaybackSnapshot(directory: directory.path))
        XCTAssertEqual(repaired.selectedId, a.id)
        XCTAssertEqual(repaired.positionMs, 0)
        XCTAssertEqual(repaired.shuffleOrder, [a.id])
        try savePlaybackSnapshot(directory: directory.path, snapshot: nil)
        XCTAssertNil(try loadPlaybackSnapshot(directory: directory.path))
    }

    func testAdaptiveArtworkPaletteAndServiceLinks() throws {
        var data = Data()
        for _ in 0..<4096 { data.append(contentsOf: [40,180,220,255]) }
        let theme = try XCTUnwrap(artworkTheme(rgba: data))
        XCTAssertNotEqual(theme.dark.accent, theme.light.accent)
        XCTAssertNotEqual(theme.dark.background, theme.light.background)
        let spotify = try parseServiceLink(input: "spotify:track:0123456789012345678901")
        XCTAssertEqual(spotify.provider, .spotify)
        XCTAssertEqual(spotify.id, "0123456789012345678901")
        let youtube = try parseServiceLink(input: "https://youtu.be/dQw4w9WgXcQ?si=test")
        XCTAssertEqual(youtube.provider, .youtube)
        XCTAssertFalse(youtube.embedUrl.contains("si="))
        XCTAssertThrowsError(try parseServiceLink(input: "https://youtube.com.invalid/watch?v=dQw4w9WgXcQ"))
    }

    func testJapaneseStringsAreBundled() throws {
        let path = try XCTUnwrap(Bundle.main.path(forResource: "ja", ofType: "lproj"))
        let japanese = try XCTUnwrap(Bundle(path: path))
        XCTAssertEqual(japanese.localizedString(forKey: "Settings", value: nil, table: nil), "設定")
        XCTAssertEqual(japanese.localizedString(forKey: "Library", value: nil, table: nil), "ライブラリ")
    }

    #if DEBUG && targetEnvironment(simulator)
    func testVisualFixtureIsReadyForWorkspace() throws {
        let root = try VisualFixture.make()
        defer { try? FileManager.default.removeItem(at: root) }
        let tracks = try listLocalTracks(directory: root.path)
        XCTAssertEqual(Set(tracks.map(\.title)), Set(["Ocean Signals", "Nightfall", "Blue Horizon"]))
        XCTAssertEqual(try listPlaylists(directory: root.path).count, 1)
        let saved = try XCTUnwrap(loadPlaybackSnapshot(directory: root.path))
        XCTAssertEqual(saved.trackIds.count, 3)
        XCTAssertEqual(tracks.first { $0.id == saved.selectedId }?.title, "Ocean Signals")
    }
    #endif

    func testStreamingAccountAuthorizationBindings() throws {
        let auth = try beginServiceAuthorization(provider: .spotify, clientId: String(repeating: "a", count: 32))
        let url = try XCTUnwrap(URLComponents(string: auth.authorizationUrl()))
        XCTAssertEqual(url.host, "accounts.spotify.com")
        XCTAssertEqual(auth.callbackScheme(), "sonora-mobile")
        XCTAssertTrue(url.queryItems?.contains(where: { $0.name == "code_challenge_method" && $0.value == "S256" }) == true)
        XCTAssertThrowsError(try auth.finish(callback: "sonora-mobile://account/spotify?code=fake&state=wrong"))
        XCTAssertThrowsError(try connectYoutubeCookie(cookie: "PREF=fake", accountIndex: 0))
    }
}
