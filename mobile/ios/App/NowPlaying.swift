import SwiftUI
import UniformTypeIdentifiers
import UIKit
import ImageIO

enum CoverDecoder {
    static func decode(_ data: Data, maxPixels: Int = 1024) -> UIImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                  kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

struct CoverArtwork: View {
    let image: UIImage?

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Rectangle().fill(.quaternary)
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                        .accessibilityLabel("Album artwork")
                } else {
                    Image(systemName: "music.note").font(.largeTitle).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

private final class Thumbnail: NSObject {
    let image: UIImage?
    init(_ image: UIImage?) { self.image = image }
}
private enum ThumbnailCache {
    static let values: NSCache<NSString, Thumbnail> = {
        let cache = NSCache<NSString, Thumbnail>()
        cache.totalCostLimit = 16 * 1024 * 1024
        cache.countLimit = 256
        return cache
    }()
    static let loader = DispatchQueue(label: "sonora.artwork.thumbnails", qos: .utility)
}

struct LocalCover: View {
    let directory: String?
    let trackID: String?
    let size: CGFloat
    @State private var thumbnail: UIImage?
    var body: some View {
        CoverArtwork(image: thumbnail).frame(width: size, height: size)
            .task(id: (directory ?? "") + (trackID ?? "") + String(Int(size))) {
                thumbnail = nil
                guard let directory, let trackID else { return }
                let pixels = max(96,min(384,Int(size*3)))
                let key = "\(directory):\(trackID):\(pixels)" as NSString
                if let cached = ThumbnailCache.values.object(forKey: key) {
                    thumbnail = cached.image
                    return
                }
                let image: UIImage? = await withCheckedContinuation { continuation in
                    ThumbnailCache.loader.async {
                        if let cached = ThumbnailCache.values.object(forKey: key) {
                            continuation.resume(returning: cached.image); return
                        }
                        let decoded = (try? localArtwork(directory: directory, trackId: trackID))
                            .flatMap { CoverDecoder.decode(Data($0), maxPixels: pixels) }
                        ThumbnailCache.values.setObject(Thumbnail(decoded), forKey: key, cost: decoded.map { Int($0.size.width*$0.size.height*4) } ?? 1)
                        continuation.resume(returning: decoded)
                    }
                }
                if !Task.isCancelled { thumbnail = image }
            }
    }
}

struct NowPlayingView: View {
    @ObservedObject var library: Library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var showingLyrics = false
    @State private var showingQueue = false
    @State private var confirmLookup = false
    @State private var importing = false
    @State private var lyricTarget: String?
    @State private var seeking = false

    private var activeLine: Int? {
        (library.onlineDetails ?? library.details)?.synced.lastIndex { Double($0.startMs) / 1000 <= library.position }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { viewport in
                ScrollView {
                    if let track = library.current {
                        VStack(spacing: 18) {
                            if sizeClass == .regular {
                                HStack(alignment: .center, spacing: 32) {
                                    CoverArtwork(image: library.artwork)
                                        .frame(width: max(0, min(420, (viewport.size.width - 80) / 2)),
                                               height: max(0, min(420, (viewport.size.width - 80) / 2)))
                                    lyrics.frame(maxWidth: .infinity)
                                }
                            } else if showingLyrics {
                                lyrics
                            } else {
                                CoverArtwork(image: library.artwork)
                                    .aspectRatio(1, contentMode: .fit)
                                    .frame(width: max(0, min(420, viewport.size.width - 48, viewport.size.height - 330)),
                                           height: max(0, min(420, viewport.size.width - 48, viewport.size.height - 330)))
                            }
                            VStack(spacing: 4) {
                                Text(track.title).font(.title2.bold()).lineLimit(2)
                                Text(track.artist).font(.body).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Slider(value: $library.position, in: 0...max(library.duration, 1), onEditingChanged: {
                                seeking = $0
                                library.isExpandedSeeking = $0
                                if !$0 { library.seek() }
                            }).disabled(library.duration <= 0)
                            HStack {
                                Text(time(library.position))
                                Spacer()
                                Text(time(library.duration))
                            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            HStack(spacing: 36) {
                                Button { library.previous() } label: {
                                    SonoraIcon(name: "skip-back", size: 26)
                                }.accessibilityLabel("Previous")
                                Button { library.toggle() } label: {
                                    SonoraIcon(name: library.playing ? "pause-filled" : "play-filled", size: 38)
                                        .frame(width: 64,height: 56).sonoraGlass(radius: 28, interactive: true)
                                }.accessibilityLabel(library.playing ? "Pause" : "Play")
                                    .accessibilityIdentifier("expanded-play-pause")
                                Button { library.next() } label: {
                                    SonoraIcon(name: "skip-forward", size: 26)
                                }.disabled(!library.hasNext).accessibilityLabel("Next")
                            }
                            HStack {
                                Button { library.toggleShuffle() } label: {
                                    SonoraIcon(name: "shuffle").padding(10)
                                        .background(library.shuffling ? Color.accentColor.opacity(0.15) : Color.clear, in: Capsule())
                                }.accessibilityLabel("Shuffle").accessibilityAddTraits(library.shuffling ? .isSelected : [])
                                Spacer()
                                Button { showingLyrics.toggle() } label: {
                                    Image(systemName: showingLyrics ? "photo" : "quote.bubble").padding(10)
                                }.accessibilityLabel(showingLyrics ? "Artwork" : "Lyrics")
                                Spacer()
                                Button { library.cycleRepeat() } label: {
                                    SonoraIcon(name: library.repeatMode == .one ? "repeat-one" : "repeat").padding(10)
                                        .background(library.repeatMode != .off ? Color.accentColor.opacity(0.15) : Color.clear, in: Capsule())
                                }.accessibilityLabel(library.repeatMode.label)
                            }
                            if showingLyrics || sizeClass == .regular {
                                if library.onlineBusy { ProgressView() }
                                if let status = library.onlineStatus { Text(status).font(.caption).foregroundStyle(.secondary) }
                                Button("Find lyrics online", systemImage: "magnifyingglass") { confirmLookup = true }
                                    .disabled(library.onlineBusy)
                            }
                            if (showingLyrics || sizeClass == .regular) && !track.remote {
                                Button("Import lyrics", systemImage: "doc.badge.plus") {
                                    lyricTarget = track.id
                                    importing = true
                                }
                            }
                        }
                        .padding(24)
                        .frame(maxWidth: sizeClass == .regular ? 1000 : 560)
                        .frame(maxWidth: .infinity)
                        .buttonStyle(.plain)
                    } else {
                        ContentUnavailableView("Nothing playing", systemImage: "music.note")
                    }
                }
            }
            .background {
                if let artwork = library.artwork, !reduceTransparency {
                    GeometryReader { proxy in
                        Image(uiImage: artwork).resizable().scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped().blur(radius: 80)
                            .overlay(.black.opacity(0.72))
                    }.ignoresSafeArea().accessibilityHidden(true)
                } else { Color.black.ignoresSafeArea() }
            }
            .preferredColorScheme(.dark)
            .tint(.white)
            .navigationTitle("Now playing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Queue", systemImage: "list.bullet") { showingQueue = true }
                        .accessibilityIdentifier("expanded-queue")
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented: $showingQueue) { PlayingQueueView(library: library) }
            .confirmationDialog("Find lyrics with LRCLIB?", isPresented: $confirmLookup, titleVisibility: .visible) {
                Button("Search") { Task { await library.lookupLyrics() } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("The song title, artist, album and duration will be sent to LRCLIB. No account credentials or audio are sent.") }
            .fileImporter(isPresented: $importing, allowedContentTypes: [
                .plainText, UTType(filenameExtension: "lrc") ?? .data
            ]) { result in
                let target = lyricTarget
                lyricTarget = nil
                switch result {
                case .success(let url):
                    if let target { Task { await library.importLyrics(url, trackID: target) } }
                case .failure(let error): library.failure = error.localizedDescription
                }
            }
            .onDisappear { library.isExpandedSeeking = false; if seeking { library.seek() } }
        }
    }

    @ViewBuilder private var lyrics: some View {
        if let details = library.onlineDetails ?? library.details, !details.synced.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(details.synced.indices, id: \.self) { index in
                            let line = details.synced[index]
                            Button {
                                library.position = Double(line.startMs) / 1000
                                library.seek()
                            } label: {
                                Text(line.text).font(.system(size: sizeClass == .regular ? 30 : 25, weight: .semibold))
                                    .foregroundStyle(index == activeLine ? Color.white : Color.white.opacity(0.40))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.id(index)
                        }
                    }.padding(.vertical, 12)
                }
                .onChange(of: activeLine, initial: true) { _, active in
                    if let active { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(active, anchor: .center) } }
                }
            }.frame(height: sizeClass == .regular ? 420 : 340)
        } else if let plain = (library.onlineDetails ?? library.details)?.plain, !plain.isEmpty {
            ScrollView { Text(plain).frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 280)
        } else {
            ContentUnavailableView("No lyrics", systemImage: "quote.bubble", description: Text(library.current?.remote == true ? "The server has not supplied lyrics for this song." : "Import a UTF-8 LRC or text file for a local song."))
                .frame(minHeight: 220)
        }
    }

    private func time(_ seconds: Double) -> String {
        let value = Int(max(0, min(seconds.isFinite ? seconds : 0, 100_000_000)))
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}
