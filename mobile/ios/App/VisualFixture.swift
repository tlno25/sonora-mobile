#if DEBUG && targetEnvironment(simulator)
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum VisualFixture {
    static var enabled: Bool {
        ProcessInfo.processInfo.arguments.contains("--sonora-ui-fixture") &&
        ProcessInfo.processInfo.environment["SONORA_UI_FIXTURE"] == "1"
    }

    static func make() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sonora-ui-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = root.path
        _ = try initializeLibrary(directory: directory)
        let names = ["Ocean Signals", "Nightfall", "Blue Horizon"]
        let cover = artwork()
        var ids: [String] = []
        for (index, title) in names.enumerated() {
            let source = root.appendingPathComponent(title + ".wav")
            try wave(title: title, track: index + 1, picture: cover).write(to: source)
            let added = try importLocalTrack(directory: directory, source: source.path, name: title + ".wav")
            ids.append(added.id)
            print("SonoraStartup: imported fixture \(index + 1)")
            try FileManager.default.removeItem(at: source)
        }
        let playlist = try createPlaylist(directory: directory, name: "Evening listening")
        for id in ids { try addPlaylistTrack(directory: directory, playlistId: playlist.id, trackId: id) }
        try setFavorite(directory: directory, trackId: ids[1], favorite: true)
        try savePlaybackSnapshot(directory: directory, snapshot: PlaybackSnapshot(
            trackIds: ids, shuffleOrder: [], selectedId: ids[0], positionMs: 2000,
            shuffle: false, repeatMode: 0))
        let lyrics = root.appendingPathComponent("fixture.lrc")
        try "[00:00.00]Ocean signals\n[00:04.00]The quiet blue\n[00:08.00]A light beyond the horizon".write(to: lyrics, atomically: true, encoding: .utf8)
        try saveLocalLyrics(directory: directory, trackId: ids[0], source: lyrics.path)
        try FileManager.default.removeItem(at: lyrics)
        return root
    }

    private static func artwork() -> Data {
        guard let ctx = CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 1024,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return Data() }
        ctx.setFillColor(red: 0.04, green: 0.16, blue: 0.25, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        for i in 0..<8 {
            let d = CGFloat(18 + i * 25)
            ctx.setStrokeColor(red: 0.18, green: 0.65 + CGFloat(i) * 0.025, blue: 0.83, alpha: 0.9)
            ctx.setLineWidth(3)
            ctx.strokeEllipse(in: CGRect(x: 128-d/2, y: 128-d/2, width: d, height: d))
        }
        guard let image = ctx.makeImage() else { return Data() }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return Data() }
        return data as Data
    }

    private static func wave(title: String, track: Int, picture: Data) -> Data {
        var body = Data()
        func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        func frame(_ name: String, _ value: Data) -> Data {
            var data = Data(name.utf8)
            var size = UInt32(value.count).bigEndian
            withUnsafeBytes(of: &size) { data.append(contentsOf: $0) }
            data.append(contentsOf: [0,0])
            data.append(value)
            return data
        }
        var format = Data()
        append(UInt16(1), to: &format); append(UInt16(1), to: &format)
        append(UInt32(16_000), to: &format); append(UInt32(32_000), to: &format)
        append(UInt16(2), to: &format); append(UInt16(16), to: &format)
        func chunk(_ name: String, _ value: Data) {
            body.append(contentsOf: name.utf8); append(UInt32(value.count), to: &body); body.append(value)
            if value.count % 2 != 0 { body.append(0) }
        }
        chunk("fmt ",format)
        var tag = Data()
        for (name,text) in [("TIT2",title),("TPE1","Sonora Studio"),("TALB","Tidal Lights"),("TPE2","Sonora Studio"),("TRCK",String(track))] {
            tag.append(frame(name, Data([0]) + Data(text.utf8)))
        }
        if !picture.isEmpty {
            var apic = Data([0]); apic.append(contentsOf: "image/png".utf8)
            apic.append(contentsOf: [0,3,0]); apic.append(picture)
            tag.append(frame("APIC",apic))
        }
        let count = tag.count
        var id3 = Data([0x49,0x44,0x33,3,0,0,UInt8((count>>21)&127),UInt8((count>>14)&127),UInt8((count>>7)&127),UInt8(count&127)])
        id3.append(tag)
        chunk("id3 ",id3)
        chunk("data",Data(repeating: 0,count: 16_000*12*2))
        var result = Data("RIFF".utf8)
        append(UInt32(body.count+4), to: &result); result.append(contentsOf: "WAVE".utf8); result.append(body)
        return result
    }
}
#endif
