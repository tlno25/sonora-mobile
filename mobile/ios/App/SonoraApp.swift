import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import Combine
import MediaPlayer
import UIKit

@main
struct SonoraApp: App {
    @StateObject private var library = Library()
    var body: some Scene { WindowGroup { LibraryView(library: library) } }
}

struct PlaybackEntry {
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: Double
    let url: URL
    let remote: Bool
    let remoteSource: RemoteSource?

    struct RemoteSource {
        let session: SubsonicSession
        let track: RemoteTrack
    }

    init(local track: LocalTrack) {
        id = track.id
        title = track.title
        artist = track.artist
        album = track.album
        duration = Double(track.durationMs) / 1000
        url = URL(fileURLWithPath: track.path)
        remote = false
        remoteSource = nil
    }

    init(remote track: RemoteTrack, url: URL, session: SubsonicSession) {
        id = "remote:" + UUID().uuidString
        title = track.title
        artist = track.artist
        album = track.album
        duration = Double(track.durationMs) / 1000
        self.url = url
        remote = true
        remoteSource = RemoteSource(session: session, track: track)
    }
}

@MainActor
final class Library: NSObject, ObservableObject {
    @Published private(set) var tracks: [LocalTrack] = []
    @Published private(set) var playlists: [LocalPlaylist] = []
    @Published private(set) var current: PlaybackEntry?
    @Published private(set) var playing = false
    @Published private(set) var duration = 0.0
    @Published var position = 0.0
    @Published private(set) var loading = true
    @Published var failure: String?
    @Published private(set) var details: TrackDetails?
    @Published private(set) var artwork: UIImage?
    @Published private(set) var shuffling = false
    @Published private(set) var repeatMode: RepeatMode = .off
    var isExpandedSeeking = false
    private var detailTask: Task<Void, Never>?
    private var originalQueue: [PlaybackEntry] = []
    private let player = AVPlayer()
    private var itemObservation: NSKeyValueObservation?
    private var controlObservation: NSKeyValueObservation?
    private var ended = false
    private var directory: URL?
    private var queue: [PlaybackEntry] = []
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
        observers.append(notifications.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] notification in
            guard let item = notification.object as? AVPlayerItem else { return }
            let id = ObjectIdentifier(item)
            Task { @MainActor in self?.finished(id: id) }
        })
        observers.append(notifications.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] notification in
            guard let item = notification.object as? AVPlayerItem else { return }
            let id = ObjectIdentifier(item)
            Task { @MainActor in self?.playbackFailed(id: id) }
        })
        controlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.updateNowPlaying() }
        }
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
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: player.rate
        ]
        if let artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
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

    var hasNext: Bool {
        guard let index else { return false }
        return QueueOrder.nextIndex(index: index, count: queue.count, repeatMode: repeatMode, automatic: false) != nil
    }

    func cycleRepeat() { repeatMode = repeatMode.next; updateNowPlaying() }

    func toggleShuffle() {
        shuffling.toggle()
        guard let index, queue.indices.contains(index) else { return }
        let id = queue[index].id
        if shuffling {
            let ordered = QueueOrder.shuffled(queue, selected: index, preservePrefix: true)
            queue = ordered.0
            self.index = ordered.1
        } else if let originalIndex = originalQueue.firstIndex(where: { $0.id == id }) {
            queue = originalQueue
            self.index = originalIndex
        }
        updateNowPlaying()
    }

    private func setQueue(_ entries: [PlaybackEntry], selected: Int) {
        originalQueue = entries
        if shuffling {
            let ordered = QueueOrder.shuffled(entries, selected: selected, preservePrefix: false)
            queue = ordered.0
            open(at: ordered.1)
        } else {
            queue = entries
            open(at: selected)
        }
    }

    private func refreshDetails() {
        detailTask?.cancel()
        details = nil
        artwork = nil
        guard let track = current else { return }
        let directory = self.directory
        let id = track.id
        detailTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> TrackDetails? in
                if let source = track.remoteSource {
                    return try? source.session.trackDetails(track: source.track)
                }
                guard let directory else { return nil }
                return try? localTrackDetails(directory: directory.path, trackId: id)
            }.value
            guard !Task.isCancelled, let self, self.current?.id == id, let result else { return }
            let image = await Task.detached(priority: .utility) { CoverDecoder.decode(Data(result.artwork)) }.value
            guard !Task.isCancelled, self.current?.id == id else { return }
            self.details = result
            self.artwork = image
            self.updateNowPlaying()
        }
    }

    func importLyrics(_ source: URL, trackID: String) async {
        guard let directory else { return }
        do {
            try await Task.detached {
                let scoped = source.startAccessingSecurityScopedResource()
                defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                try saveLocalLyrics(directory: directory.path, trackId: trackID, source: source.path)
            }.value
            if current?.id == trackID { refreshDetails() }
        } catch { failure = error.localizedDescription }
    }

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
        setQueue(context.map { PlaybackEntry(local: $0) }, selected: selected)
    }

    func playRemote(_ entries: [PlaybackEntry], at selected: Int) {
        guard entries.indices.contains(selected) else { return }
        setQueue(entries, selected: selected)
    }

    func disconnectRemote() {
        guard current?.remote == true else { return }
        player.pause()
        itemObservation = nil
        player.replaceCurrentItem(with: nil)
        queue = []
        originalQueue = []
        index = nil
        current = nil
        refreshDetails()
        duration = 0
        position = 0
        playing = false
        ended = false
        updateNowPlaying()
    }

    private var currentTime: Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private func open(at selected: Int) {
        guard queue.indices.contains(selected) else { return }
        let track = queue[selected]
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            player.pause()
            itemObservation = nil
            let item = AVPlayerItem(url: track.url)
            player.replaceCurrentItem(with: item)
            index = selected
            current = track
            refreshDetails()
            duration = track.duration
            position = 0
            ended = false
            playing = true
            itemObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
                let id = ObjectIdentifier(observed)
                Task { @MainActor in self?.itemChanged(id: id) }
            }
            player.play()
            updateNowPlaying()
        } catch {
            failure = track.remote ? "Unable to start server playback." : error.localizedDescription
        }
    }

    private func playbackFailed(id: ObjectIdentifier) {
        guard let item = player.currentItem, ObjectIdentifier(item) == id else { return }
        player.pause()
        playing = false
        failure = current?.remote == true ? "Server playback failed." : "Unable to play this audio file."
        updateNowPlaying()
    }

    private func itemChanged(id: ObjectIdentifier) {
        guard let item = player.currentItem, ObjectIdentifier(item) == id else { return }
        if item.status == .failed {
            playbackFailed(id: id)
            return
        } else if item.status == .readyToPlay {
            let seconds = item.duration.seconds
            if seconds.isFinite && seconds > 0 { duration = seconds }
        }
        updateNowPlaying()
    }

    func toggle() { setPlaying(!playing) }

    func setPlaying(_ desired: Bool) {
        guard player.currentItem != nil else { return }
        if !desired {
            player.pause()
            playing = false
        } else {
            do {
                try AVAudioSession.sharedInstance().setActive(true)
                if ended {
                    player.seek(to: .zero)
                    ended = false
                }
                player.play()
                playing = true
            } catch { failure = "Unable to activate playback." }
        }
        position = currentTime
        updateNowPlaying()
    }

    func seek() {
        guard position.isFinite, duration.isFinite, duration > 0 else { return }
        let target = min(max(position, 0), duration)
        ended = false
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        updateNowPlaying()
    }

    func previous() {
        guard let index else { return }
        if currentTime > 3 || index == 0 { position = 0; seek() }
        else { open(at: index - 1) }
    }

    func next() {
        guard let index, let next = QueueOrder.nextIndex(index: index, count: queue.count, repeatMode: repeatMode, automatic: false) else { return }
        open(at: next)
    }

    func update(seeking: Bool) {
        if !seeking && !isExpandedSeeking { position = duration > 0 ? min(currentTime, duration) : 0 }
        if let item = player.currentItem {
            let seconds = item.duration.seconds
            if seconds.isFinite && seconds > 0 && abs(seconds - duration) > 0.1 { duration = seconds }
        }
    }

    private func finished(id: ObjectIdentifier) {
        guard let item = player.currentItem, ObjectIdentifier(item) == id else { return }
        if let index, let next = QueueOrder.nextIndex(index: index, count: queue.count, repeatMode: repeatMode, automatic: true) { open(at: next) }
        else {
            ended = true
            playing = false
            position = duration
            updateNowPlaying()
        }
    }

}

struct LibraryView: View {
    @ObservedObject var library: Library
    @StateObject private var remote = RemoteLibrary()
    @State private var showRemote = false
    @State private var showPlayer = false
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
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Server", systemImage: "server.rack") { showRemote = true }
                    Button("Import", systemImage: "plus") { importing = true }.disabled(library.loading)
                }
            }
            .sheet(isPresented: $showRemote) {
                RemoteLibraryView(model: remote, library: library)
            }
            .sheet(isPresented: $showPlayer) { NowPlayingView(library: library) }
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
                Button { showPlayer = true } label: {
                    HStack(spacing: 12) {
                        CoverArtwork(image: library.artwork).frame(width: 48, height: 48)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(track.title).font(.headline).lineLimit(1)
                            if !track.artist.isEmpty {
                                Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.up").foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Open now playing")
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
