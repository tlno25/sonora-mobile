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
}
