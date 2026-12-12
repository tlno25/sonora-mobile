import SwiftUI
import UniformTypeIdentifiers
import UIKit
import ImageIO

enum CoverDecoder {
    static func decode(_ data: Data) -> UIImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1024,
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

struct NowPlayingView: View {
    @ObservedObject var library: Library
    @Environment(\.dismiss) private var dismiss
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
            ScrollView {
                if let track = library.current {
                    VStack(spacing: 18) {
                        if showingLyrics {
                            lyrics
                        } else {
                            CoverArtwork(image: library.artwork)
                                .aspectRatio(1, contentMode: .fit)
                                .frame(maxWidth: 420)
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
                                Image(systemName: "backward.fill").font(.title)
                            }.accessibilityLabel("Previous")
                            Button { library.toggle() } label: {
                                Image(systemName: library.playing ? "pause.fill" : "play.fill").font(.system(size: 42))
                            }.accessibilityLabel(library.playing ? "Pause" : "Play")
                            Button { library.next() } label: {
                                Image(systemName: "forward.fill").font(.title)
                            }.disabled(!library.hasNext).accessibilityLabel("Next")
                        }
                        HStack {
                            Button { library.toggleShuffle() } label: {
                                Image(systemName: "shuffle").padding(10)
                                    .background(library.shuffling ? Color.accentColor.opacity(0.15) : Color.clear, in: Capsule())
                            }.accessibilityLabel("Shuffle").accessibilityAddTraits(library.shuffling ? .isSelected : [])
                            Spacer()
                            Button { showingLyrics.toggle() } label: {
                                Image(systemName: showingLyrics ? "photo" : "quote.bubble").padding(10)
                            }.accessibilityLabel(showingLyrics ? "Artwork" : "Lyrics")
                            Spacer()
                            Button { library.cycleRepeat() } label: {
                                Image(systemName: library.repeatMode == .one ? "repeat.1" : "repeat").padding(10)
                                    .background(library.repeatMode != .off ? Color.accentColor.opacity(0.15) : Color.clear, in: Capsule())
                            }.accessibilityLabel(library.repeatMode.label)
                        }
                        if showingLyrics {
                            if library.onlineBusy { ProgressView() }
                            if let status = library.onlineStatus { Text(status).font(.caption).foregroundStyle(.secondary) }
                            Button("Find lyrics online", systemImage: "magnifyingglass") { confirmLookup = true }
                                .disabled(library.onlineBusy)
                        }
                        if showingLyrics && !track.remote {
                            Button("Import lyrics", systemImage: "doc.badge.plus") {
                                lyricTarget = track.id
                                importing = true
                            }
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
                    .buttonStyle(.plain)
                } else {
                    ContentUnavailableView("Nothing playing", systemImage: "music.note")
                }
            }
            .navigationTitle("Now playing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Queue", systemImage: "list.bullet") { showingQueue = true }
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
                                Text(line.text).font(.title3.weight(index == activeLine ? .bold : .medium))
                                    .foregroundStyle(index == activeLine ? Color.primary : Color.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.id(index)
                        }
                    }.padding(.vertical, 12)
                }
                .onChange(of: activeLine, initial: true) { _, active in
                    if let active { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(active, anchor: .center) } }
                }
            }.frame(height: 280)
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
