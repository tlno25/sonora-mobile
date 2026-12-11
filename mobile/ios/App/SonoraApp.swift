import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import Combine

@main
struct SonoraApp: App {
    var body: some Scene { WindowGroup { LibraryView() } }
}

@MainActor
final class Library: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var tracks: [LocalTrack] = []
    @Published private(set) var current: LocalTrack?
    @Published private(set) var playing = false
    @Published private(set) var duration = 0.0
    @Published var position = 0.0
    @Published private(set) var loading = true
    @Published var failure: String?
    private var player: AVAudioPlayer?
    private var directory: URL?
    private var queue: [LocalTrack] = []
    private var index: Int?

    var hasNext: Bool { index.map { $0 + 1 < queue.count } ?? false }

    func load() async {
        guard directory == nil else { return }
        loading = true
        defer { loading = false }
        do {
            let folder = try FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("Sonora", isDirectory: true)
            let rows = try await Task.detached {
                _ = try initializeLibrary(directory: folder.path)
                return try listLocalTracks(directory: folder.path)
            }.value
            directory = folder
            tracks = rows
        } catch { failure = error.localizedDescription }
    }

    func importAudio(_ source: URL) async {
        guard let directory, !loading else { return }
        loading = true
        failure = nil
        defer { loading = false }
        do {
            let result = try await Task.detached {
                let scoped = source.startAccessingSecurityScopedResource()
                defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                let added = try importLocalTrack(directory: directory.path, source: source.path,
                                                 name: source.lastPathComponent)
                return (added, try listLocalTracks(directory: directory.path))
            }.value
            tracks = result.1
            play(result.0)
        } catch { failure = error.localizedDescription }
    }

    func play(_ track: LocalTrack) {
        guard let selected = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        queue = tracks
        open(at: selected)
    }

    private func open(at selected: Int) {
        guard queue.indices.contains(selected) else { return }
        let track = queue[selected]
        do {
            let next = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: track.path))
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            player?.stop()
            next.delegate = self
            player = next
            index = selected
            current = track
            duration = next.duration
            position = 0
            playing = next.play()
            if !playing { failure = "Playback could not start." }
        } catch { failure = error.localizedDescription }
    }

    func toggle() {
        guard let player else { return }
        if player.isPlaying { player.pause() }
        else {
            do {
                try AVAudioSession.sharedInstance().setActive(true)
                if player.currentTime >= player.duration { player.currentTime = 0 }
                _ = player.play()
            } catch { failure = error.localizedDescription }
        }
        playing = player.isPlaying
    }

    func seek() {
        player?.currentTime = min(max(position, 0), duration)
    }

    func previous() {
        guard let index else { return }
        if position > 3 || index == 0 { position = 0; seek() }
        else { open(at: index - 1) }
    }

    func next() {
        guard let index, hasNext else { return }
        open(at: index + 1)
    }

    func update(seeking: Bool) {
        playing = player?.isPlaying ?? false
        if !seeking { position = player?.currentTime ?? 0 }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let identifier = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let active = self.player,
                  ObjectIdentifier(active) == identifier else { return }
            self.playing = false
            if flag && self.hasNext { self.next() }
        }
    }
}

struct LibraryView: View {
    @StateObject private var library = Library()
    @State private var importing = false
    @State private var seeking = false
    private let tick = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            List {
                if library.loading { ProgressView() }
                if !library.loading && library.tracks.isEmpty {
                    ContentUnavailableView("No music", systemImage: "music.note",
                        description: Text("Import an audio file to start listening."))
                }
                ForEach(library.tracks, id: \.id) { track in
                    Button { library.play(track) } label: {
                        HStack {
                            Image(systemName: library.current?.id == track.id ? "waveform" : "music.note")
                                .frame(width: 30)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading) {
                                Text(track.title).foregroundStyle(.primary).lineLimit(1)
                                let detail = [track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · ")
                                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Library")
            .toolbar { Button("Import", systemImage: "plus") { importing = true }.disabled(library.loading) }
            .safeAreaInset(edge: .bottom) { playerControls }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
                switch result {
                case .success(let source): Task { await library.importAudio(source) }
                case .failure(let error): library.failure = error.localizedDescription
                }
            }
            .onReceive(tick) { _ in library.update(seeking: seeking) }
            .task { await library.load() }
            .alert("Sonora", isPresented: Binding(get: { library.failure != nil }, set: { if !$0 { library.failure = nil } })) {
                Button("OK", role: .cancel) { library.failure = nil }
            } message: { Text(library.failure ?? "") }
        }
    }

    @ViewBuilder private var playerControls: some View {
        if let track = library.current {
            VStack(alignment: .leading, spacing: 8) {
                Text(track.title).font(.headline).lineLimit(1)
                if !track.artist.isEmpty {
                    Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Slider(value: $library.position, in: 0...max(library.duration, 1), onEditingChanged: {
                    seeking = $0
                    if !$0 { library.seek() }
                }).disabled(library.duration <= 0)
                HStack {
                    Spacer()
                    Button { library.previous() } label: { Image(systemName: "backward.fill") }
                        .accessibilityLabel("Previous")
                    Spacer()
                    Button { library.toggle() } label: {
                        Image(systemName: library.playing ? "pause.fill" : "play.fill").font(.title)
                    }.accessibilityLabel(library.playing ? "Pause" : "Play")
                    Spacer()
                    Button { library.next() } label: { Image(systemName: "forward.fill") }
                        .accessibilityLabel("Next").disabled(!library.hasNext)
                    Spacer()
                }
                .buttonStyle(.borderless)
            }
            .padding()
            .background(.regularMaterial)
        }
    }
}
