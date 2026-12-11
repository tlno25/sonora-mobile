import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import Combine
import MediaPlayer

@main
struct SonoraApp: App {
    @StateObject private var library = Library()
    var body: some Scene { WindowGroup { LibraryView(library: library) } }
}

@MainActor
final class Library: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var tracks: [LocalTrack] = []
    @Published private(set) var playlists: [LocalPlaylist] = []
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
    private var commandTargets: [(MPRemoteCommand, Any)] = []
    private var observers: [NSObjectProtocol] = []
    private var interruptedPlayback = false
    private var editingPlaylists = false

    override init() {
        super.init()
        let center = MPRemoteCommandCenter.shared()
        func bind(_ command: MPRemoteCommand, _ operation: @escaping @MainActor (Library) -> Void) {
            let token = command.addTarget { [weak self] _ in
                guard let self else { return .commandFailed }
                Task { @MainActor in operation(self) }
                return .success
            }
            commandTargets.append((command, token))
        }
        bind(center.playCommand) { $0.setPlaying(true) }
        bind(center.pauseCommand) { $0.setPlaying(false) }
        bind(center.togglePlayPauseCommand) { $0.toggle() }
        bind(center.previousTrackCommand) { $0.previous() }
        bind(center.nextTrackCommand) { $0.next() }
        let seekToken = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let seek = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let seconds = seek.positionTime
            Task { @MainActor in self.position = seconds; self.seek() }
            return .success
        }
        commandTargets.append((center.changePlaybackPositionCommand, seekToken))
        let notifications = NotificationCenter.default
        observers.append(notifications.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in self?.interruption(type: type, options: options) }
        })
        observers.append(notifications.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                Task { @MainActor in self?.setPlaying(false) }
            }
        })
        updateNowPlaying()
    }

    deinit {
        for (command, token) in commandTargets { command.removeTarget(token) }
        for token in observers { NotificationCenter.default.removeObserver(token) }
    }

    private func interruption(type: UInt?, options: UInt) {
        switch type.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) {
        case .began:
            interruptedPlayback = playing
            setPlaying(false)
        case .ended:
            let shouldResume = interruptedPlayback && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
            interruptedPlayback = false
            if shouldResume { setPlaying(true) }
        default: break
        }
    }

    private func updateNowPlaying() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = current != nil
        center.pauseCommand.isEnabled = current != nil
        center.togglePlayPauseCommand.isEnabled = current != nil
        center.previousTrackCommand.isEnabled = current != nil
        center.nextTrackCommand.isEnabled = hasNext
        center.changePlaybackPositionCommand.isEnabled = duration > 0
        guard let track = current else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player?.currentTime ?? position,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0
        ]
    }

    func editPlaylists(_ operation: @escaping @Sendable (String) throws -> Void) async {
        guard let directory, !editingPlaylists else { return }
        editingPlaylists = true
        defer { editingPlaylists = false }
        do {
            playlists = try await Task.detached {
                try operation(directory.path)
                return try listPlaylists(directory: directory.path)
            }.value
        } catch { failure = error.localizedDescription }
    }

    func songs(in playlist: LocalPlaylist) -> [LocalTrack] {
        let map = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        return playlist.trackIds.compactMap { map[$0] }
    }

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
                return (try listLocalTracks(directory: folder.path), try listPlaylists(directory: folder.path))
            }.value
            directory = folder
            tracks = rows.0
            playlists = rows.1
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

    func play(_ track: LocalTrack, in songs: [LocalTrack]? = nil) {
        let context = songs ?? tracks
        guard let selected = context.firstIndex(where: { $0.id == track.id }) else { return }
        queue = context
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
            updateNowPlaying()
        } catch { failure = error.localizedDescription }
    }

    func toggle() { setPlaying(!playing) }

    func setPlaying(_ desired: Bool) {
        guard let player else { return }
        if !desired { player.pause() }
        else {
            do {
                try AVAudioSession.sharedInstance().setActive(true)
                if player.currentTime >= player.duration { player.currentTime = 0 }
                _ = player.play()
            } catch { failure = error.localizedDescription }
        }
        playing = player.isPlaying
        position = player.currentTime
        updateNowPlaying()
    }

    func seek() {
        player?.currentTime = min(max(position, 0), duration)
        updateNowPlaying()
    }

    func previous() {
        guard let index else { return }
        if (player?.currentTime ?? position) > 3 || index == 0 { position = 0; seek() }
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
            else { self.position = self.duration; self.updateNowPlaying() }
        }
    }
}

struct LibraryView: View {
    @ObservedObject var library: Library
    @State private var importing = false
    @State private var query = ""
    @State private var newPlaylist = false
    @State private var playlistName = ""
    @State private var selectedPlaylist: String?
    @State private var deletingPlaylist: LocalPlaylist?
    @State private var seeking = false
    private let tick = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    private var visibleTracks: [LocalTrack] {
        let base = library.playlists.first(where: { $0.id == selectedPlaylist }).map { library.songs(in: $0) } ?? library.tracks
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? base : base.filter { [$0.title, $0.artist, $0.album].contains { $0.localizedCaseInsensitiveContains(text) } }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Playlists") {
                    Button { selectedPlaylist = nil } label: {
                        Label("All songs", systemImage: selectedPlaylist == nil ? "checkmark.circle.fill" : "music.note.list")
                    }
                    ForEach(library.playlists, id: \.id) { playlist in
                        Button { selectedPlaylist = playlist.id } label: {
                            Label(playlist.name, systemImage: selectedPlaylist == playlist.id ? "checkmark.circle.fill" : "music.note.list")
                        }
                        .swipeActions { Button("Delete", role: .destructive) { deletingPlaylist = playlist } }
                    }
                    Button("New playlist", systemImage: "plus") { playlistName = ""; newPlaylist = true }
                }
                if library.loading { ProgressView() }
                if !library.loading && library.tracks.isEmpty {
                    ContentUnavailableView("No music", systemImage: "music.note",
                        description: Text("Import an audio file to start listening."))
                }
                ForEach(visibleTracks, id: \.id) { track in
                    Button { library.play(track, in: visibleTracks) } label: {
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
                    .contextMenu {
                        if let selectedPlaylist {
                            Button("Remove from playlist", role: .destructive) {
                                Task { await library.editPlaylists { try removePlaylistTrack(directory: $0, playlistId: selectedPlaylist, trackId: track.id) } }
                            }
                        } else {
                            ForEach(library.playlists, id: \.id) { playlist in
                                Button("Add to \(playlist.name)") {
                                    Task { await library.editPlaylists { try addPlaylistTrack(directory: $0, playlistId: playlist.id, trackId: track.id) } }
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Search music")
            .navigationTitle("Library")
            .alert("New playlist", isPresented: $newPlaylist) {
                TextField("Name", text: $playlistName)
                Button("Create") {
                    let name = playlistName
                    Task { await library.editPlaylists { _ = try createPlaylist(directory: $0, name: name) } }
                }.disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete playlist?", isPresented: Binding(get: { deletingPlaylist != nil }, set: { if !$0 { deletingPlaylist = nil } }), titleVisibility: .visible, presenting: deletingPlaylist) { playlist in
                Button("Delete", role: .destructive) {
                    if selectedPlaylist == playlist.id { selectedPlaylist = nil }
                    Task { await library.editPlaylists { try deletePlaylist(directory: $0, playlistId: playlist.id) } }
                }
            } message: { _ in Text("Songs will remain in your library.") }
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
