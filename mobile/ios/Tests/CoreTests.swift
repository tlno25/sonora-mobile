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
}
