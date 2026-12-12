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
        let session: ServerSession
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

    init(remote track: RemoteTrack, url: URL, session: ServerSession) {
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
    @Published private(set) var favorites: Set<String> = []
    @Published private(set) var playlists: [LocalPlaylist] = []
    @Published private(set) var current: PlaybackEntry?
    @Published private(set) var playing = false
    @Published private(set) var duration = 0.0
    @Published var position = 0.0
    @Published private(set) var loading = true
    @Published var failure: String?
    @Published private(set) var details: TrackDetails?
    @Published private(set) var artwork: UIImage?
    @Published private(set) var onlineDetails: TrackDetails?
    @Published private(set) var onlineBusy = false
    @Published private(set) var onlineStatus: String?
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
    private var loadingLibrary = false
    @Published private(set) var queue: [PlaybackEntry] = []
    @Published private(set) var index: Int?
    private let snapshotWriter = DispatchQueue(label: "sonora.playback.snapshot", qos: .utility)
    private var lastSnapshot: PlaybackSnapshot?
    private var hasSubmittedSnapshot = false
    private var pendingPosition: Double?
    private var restoringSeek = false
    private var seekGeneration = 0
    private var periodicCheckpoint: Any?
    private var commandTargets: [(MPRemoteCommand, Any)] = []
    private var observers: [NSObjectProtocol] = []
    private var interruptedPlayback = false
    private var editingPlaylists = false
    private var editingFavorites = false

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
        observers.append(notifications.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.persistSnapshot() }
        })
        periodicCheckpoint = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 10, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.persistSnapshot() }
        }
        updateNowPlaying()
    }

    deinit {
        if let periodicCheckpoint { player.removeTimeObserver(periodicCheckpoint) }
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

    func toggleFavorite(_ track: LocalTrack) async {
        guard let directory, !editingFavorites else { return }
        editingFavorites = true
        defer { editingFavorites = false }
        let favorite = !favorites.contains(track.id)
        do {
            favorites = try await Task.detached {
                try setFavorite(directory: directory.path, trackId: track.id, favorite: favorite)
                return Set(try listFavoriteIds(directory: directory.path))
            }.value
        } catch { failure = "Could not update favorites." }
    }

    func deleteTrack(_ track: LocalTrack) async {
        guard let directory, !loading, !editingPlaylists, !editingFavorites else { return }
        guard !queue.contains(where: { $0.id == track.id }) else {
            failure = "Remove the song from the playback queue before deleting it."
            return
        }
        loading = true
        defer { loading = false }
        do {
            try await Task.detached {
                try deleteLocalTrack(directory: directory.path, trackId: track.id)
            }.value
        } catch { failure = "Could not fully remove the imported file." }
        do {
            let rows = try await Task.detached {
                (try listLocalTracks(directory: directory.path), try listPlaylists(directory: directory.path),
                    try listFavoriteIds(directory: directory.path))
            }.value
            tracks = rows.0
            playlists = rows.1
            favorites = Set(rows.2)
        } catch { failure = "Could not refresh the library." }
    }

    func songs(in playlist: LocalPlaylist) -> [LocalTrack] {
        let map = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        return playlist.trackIds.compactMap { map[$0] }
    }

    var hasNext: Bool {
        guard let index else { return false }
        return QueueOrder.nextIndex(index: index, count: queue.count, repeatMode: repeatMode, automatic: false) != nil
    }

    func cycleRepeat() { repeatMode = repeatMode.next; updateNowPlaying(); persistSnapshot() }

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
        persistSnapshot()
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

    private func persistSnapshot(positionOverride: Double? = nil) {
        guard let directory else { return }
        var snapshot: PlaybackSnapshot?
        if let current, !current.remote, !queue.isEmpty, queue.count <= 10_000,
           queue.allSatisfy({ !$0.remote }) {
            let seconds = positionOverride ?? currentTime
            let milliseconds = UInt64(max(0, min(seconds.isFinite ? seconds * 1000 : 0, 604_800_000)))
            snapshot = PlaybackSnapshot(trackIds: originalQueue.map(\.id),
                shuffleOrder: shuffling ? queue.map(\.id) : [],
                selectedId: current.id, positionMs: milliseconds,
                shuffle: shuffling, repeatMode: UInt8(repeatMode.rawValue))
        }
        if hasSubmittedSnapshot && lastSnapshot == snapshot { return }
        hasSubmittedSnapshot = true
        lastSnapshot = snapshot
        let value = snapshot
        snapshotWriter.async { [weak self] in
            do { try savePlaybackSnapshot(directory: directory.path, snapshot: value) }
            catch {
                Task { @MainActor [weak self] in
                    if self?.lastSnapshot == value { self?.hasSubmittedSnapshot = false }
                }
            }
        }
    }

    private func restoreSnapshot(_ snapshot: PlaybackSnapshot) {
        let byID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        let original = snapshot.trackIds.compactMap { byID[$0] }.map { PlaybackEntry(local: $0) }
        guard !original.isEmpty else { return }
        let entries = Dictionary(uniqueKeysWithValues: original.map { ($0.id, $0) })
        originalQueue = original
        shuffling = snapshot.shuffle
        repeatMode = RepeatMode(rawValue: Int(snapshot.repeatMode)) ?? .off
        queue = shuffling ? snapshot.shuffleOrder.compactMap { entries[$0] } : original
        if queue.count != original.count { shuffling = false; queue = original }
        let selected = queue.firstIndex(where: { $0.id == snapshot.selectedId }) ?? 0
        let seconds = queue[selected].id == snapshot.selectedId ? Double(snapshot.positionMs) / 1000 : 0
        open(at: selected, autoplay: false, start: seconds)
    }

    func selectQueueEntry(_ id: String) {
        if let selected = queue.firstIndex(where: { $0.id == id }) { open(at: selected) }
    }

    func canEnqueue(_ track: LocalTrack) -> Bool {
        !shuffling && current?.remote != true && current?.id != track.id
    }

    func enqueue(_ track: LocalTrack, next: Bool) {
        guard canEnqueue(track) else { return }
        let entry = PlaybackEntry(local: track)
        guard let current else {
            originalQueue = [entry]
            queue = originalQueue
            open(at: 0, autoplay: false)
            return
        }
        queue.removeAll { $0.id == entry.id }
        guard let selected = queue.firstIndex(where: { $0.id == current.id }) else { return }
        queue.insert(entry, at: next ? selected + 1 : queue.count)
        originalQueue = queue
        index = selected
        updateNowPlaying()
        persistSnapshot()
    }

    func removeQueueEntry(_ id: String) {
        guard let current, current.id != id else { return }
        queue.removeAll { $0.id == id }
        originalQueue.removeAll { $0.id == id }
        index = queue.firstIndex { $0.id == current.id }
        updateNowPlaying()
        persistSnapshot()
    }

    func moveQueueEntry(_ id: String, by step: Int) {
        guard !shuffling, let index, let from = queue.firstIndex(where: { $0.id == id }) else { return }
        let to = from + step
        guard from > index, to > index, queue.indices.contains(to) else { return }
        queue.swapAt(from, to)
        originalQueue = queue
        updateNowPlaying()
        persistSnapshot()
    }

    func clearUpcoming() {
        guard let index, queue.indices.contains(index), index + 1 < queue.count else { return }
        let removed = Set(queue.dropFirst(index + 1).map(\.id))
        queue.removeSubrange((index + 1)..<queue.count)
        originalQueue.removeAll { removed.contains($0.id) }
        updateNowPlaying()
        persistSnapshot()
    }

    private func refreshDetails() {
        detailTask?.cancel()
        details = nil
        artwork = nil
        onlineDetails = nil
        onlineStatus = nil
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

    func lookupLyrics() async {
        guard let track = current, !onlineBusy else { return }
        onlineBusy = true
        onlineStatus = nil
        defer { onlineBusy = false }
        let ms = UInt64(max(0, min(duration.isFinite ? duration * 1000 : 0, 604_800_000)))
        do {
            let result = try await Task.detached {
                try lookupOnlineLyrics(title: track.title, artist: track.artist, album: track.album, durationMs: ms)
            }.value
            guard current?.id == track.id else { return }
            onlineDetails = result
            onlineStatus = result == nil ? "No matching lyrics found." : "Lyrics from LRCLIB"
        } catch {
            if current?.id == track.id { onlineStatus = "Lyrics lookup failed." }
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

    func load(directoryOverride: URL? = nil) async {
        guard directory == nil, !loadingLibrary else { return }
        loadingLibrary = true
        loading = true
        defer { loading = false; loadingLibrary = false }
        do {
            let folder: URL
            if let directoryOverride { folder = directoryOverride }
            else {
                folder = try FileManager.default.url(for: .applicationSupportDirectory,
                    in: .userDomainMask, appropriateFor: nil, create: true)
                    .appendingPathComponent("Sonora", isDirectory: true)
            }
            let rows = try await Task.detached {
                _ = try initializeLibrary(directory: folder.path)
                return (try listLocalTracks(directory: folder.path), try listPlaylists(directory: folder.path), try? loadPlaybackSnapshot(directory: folder.path), try listFavoriteIds(directory: folder.path))
            }.value
            directory = folder
            tracks = rows.0
            playlists = rows.1
            favorites = Set(rows.3)
            if current == nil, let snapshot = rows.2 { restoreSnapshot(snapshot) }
            else if current != nil { persistSnapshot() }
        } catch { failure = error.localizedDescription }
    }

    func importAudio(_ sources: [URL]) async {
        guard let directory, !loading, !sources.isEmpty else { return }
        loading = true
        failure = nil
        defer { loading = false }
        do {
            let result = try await Task.detached {
                var first: LocalTrack?
                var failures = 0
                for source in sources {
                    let scoped = source.startAccessingSecurityScopedResource()
                    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                    do {
                        let added = try importLocalTrack(directory: directory.path, source: source.path, name: source.lastPathComponent)
                        if first == nil { first = added }
                    } catch { failures += 1 }
                }
                return (first, try listLocalTracks(directory: directory.path), failures)
            }.value
            tracks = result.1
            if current == nil, let first = result.0 { play(first) }
            if result.2 > 0 { failure = "\(result.2) file(s) could not be imported." }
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
        stopAndClearQueue()
    }

    func stopAndClearQueue() {
        player.pause()
        itemObservation = nil
        player.replaceCurrentItem(with: nil)
        queue = []
        originalQueue = []
        index = nil
        current = nil
        pendingPosition = nil
        restoringSeek = false
        seekGeneration &+= 1
        refreshDetails()
        duration = 0
        position = 0
        playing = false
        ended = false
        updateNowPlaying()
        persistSnapshot()
    }

    private var currentTime: Double {
        if let pendingPosition { return pendingPosition }
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private func open(at selected: Int, autoplay: Bool = true, start: Double = 0) {
        guard queue.indices.contains(selected) else { return }
        let track = queue[selected]
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            if autoplay { try AVAudioSession.sharedInstance().setActive(true) }
            player.pause()
            itemObservation = nil
            let item = AVPlayerItem(url: track.url)
            player.replaceCurrentItem(with: item)
            index = selected
            current = track
            refreshDetails()
            duration = track.duration
            let initial = start.isFinite ? max(0, min(start, track.duration > 0 ? max(0, track.duration - 0.01) : start)) : 0
            restoringSeek = false
            seekGeneration &+= 1
            pendingPosition = initial > 0 ? initial : nil
            position = initial
            ended = false
            playing = autoplay
            itemObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
                let id = ObjectIdentifier(observed)
                Task { @MainActor in self?.itemChanged(id: id) }
            }
            if autoplay && pendingPosition == nil { player.play() }
            updateNowPlaying()
            persistSnapshot()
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
            if let target = pendingPosition, !restoringSeek {
                restoringSeek = true
                let generation = seekGeneration
                let time = min(target, duration > 0 ? max(0, duration - 0.01) : target)
                player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] success in
                    Task { @MainActor in
                        guard let self, let item = self.player.currentItem, ObjectIdentifier(item) == id,
                              self.pendingPosition == target, self.seekGeneration == generation else { return }
                        self.pendingPosition = nil
                        self.restoringSeek = false
                        self.position = success ? time : self.currentTime
                        if self.playing { self.player.play() }
                        self.updateNowPlaying()
                        self.persistSnapshot()
                    }
                }
            }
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
                try AVAudioSession.sharedInstance().setCategory(.playback)
                try AVAudioSession.sharedInstance().setActive(true)
                if ended {
                    player.seek(to: .zero)
                    ended = false
                }
                playing = true
                if pendingPosition == nil { player.play() }
            } catch { failure = "Unable to activate playback." }
        }
        position = currentTime
        updateNowPlaying()
        persistSnapshot()
    }

    func seek() {
        guard position.isFinite, duration.isFinite, duration > 0 else { return }
        let target = min(max(position, 0), duration)
        ended = false
        pendingPosition = nil
        restoringSeek = false
        seekGeneration &+= 1
        let generation = seekGeneration
        guard let item = player.currentItem else { return }
        let id = ObjectIdentifier(item)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in
                guard let self, let item = self.player.currentItem, ObjectIdentifier(item) == id,
                      self.seekGeneration == generation else { return }
                if self.playing { self.player.play() }
                self.updateNowPlaying()
                self.persistSnapshot()
            }
        }
        persistSnapshot(positionOverride: target)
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
            persistSnapshot()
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
    @State private var browse = "Songs"
    @State private var selectedGroup: LibraryGroup?
    private struct LibraryGroup: Hashable {
        let name: String
        let subtitle: String
    }
    private func groupKey(_ track: LocalTrack) -> LibraryGroup {
        if browse == "Albums" {
            return LibraryGroup(name: track.album.isEmpty ? "Unknown album" : track.album,
                subtitle: track.albumArtist.isEmpty ? "Unknown artist" : track.albumArtist)
        }
        return LibraryGroup(name: track.artist.isEmpty ? "Unknown artist" : track.artist, subtitle: "")
    }
    private var showingGroups: Bool {
        selectedPlaylist == nil && selectedGroup == nil && (browse == "Albums" || browse == "Artists")
    }
    private var groups: [LibraryGroup] {
        Set(visibleTracks.map(groupKey)).sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
    @State private var newPlaylist = false
    @State private var playlistName = ""
    @State private var selectedPlaylist: String?
    @State private var deletingPlaylist: LocalPlaylist?
    @State private var renamingPlaylist: LocalPlaylist?
    @State private var deletingTrack: LocalTrack?
    @State private var seeking = false
    private let tick = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    private var visibleTracks: [LocalTrack] {
        let base = library.playlists.first(where: { $0.id == selectedPlaylist }).map { library.songs(in: $0) } ?? library.tracks
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = base.filter { track in
            (browse != "Favorites" || library.favorites.contains(track.id)) &&
            (selectedGroup == nil || selectedGroup == groupKey(track)) &&
            (text.isEmpty || [track.title, track.artist, track.album, track.albumArtist].contains { $0.localizedCaseInsensitiveContains(text) })
        }
        if browse == "Albums", selectedGroup != nil {
            return filtered.sorted { lhs, rhs in
                if lhs.discNumber != rhs.discNumber { return lhs.discNumber < rhs.discNumber }
                let a = lhs.trackNumber == 0 ? UInt32.max : lhs.trackNumber
                let b = rhs.trackNumber == 0 ? UInt32.max : rhs.trackNumber
                if a != b { return a < b }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
        }
        return filtered
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Library", selection: Binding(get: { browse }, set: { browse = $0; selectedPlaylist = nil; selectedGroup = nil })) {
                        ForEach(["Songs", "Albums", "Artists", "Favorites"], id: \.self) { Text($0).tag($0) }
                    }.pickerStyle(.segmented)
                    if let selectedGroup {
                        Button { self.selectedGroup = nil } label: {
                            Label(selectedGroup.name, systemImage: "chevron.left")
                        }
                    }
                }
                Section("Playlists") {
                    Button { selectedPlaylist = nil; browse = "Songs"; selectedGroup = nil } label: {
                        Label("All songs", systemImage: selectedPlaylist == nil ? "checkmark.circle.fill" : "music.note.list")
                    }
                    ForEach(library.playlists, id: \.id) { playlist in
                        Button { browse = "Songs"; selectedGroup = nil; selectedPlaylist = playlist.id } label: {
                            Label(playlist.name, systemImage: selectedPlaylist == playlist.id ? "checkmark.circle.fill" : "music.note.list")
                        }
                         .swipeActions {
                            Button("Delete", role: .destructive) { deletingPlaylist = playlist }
                            Button("Rename") { playlistName = playlist.name; renamingPlaylist = playlist }.tint(Color.accentColor)
                        }
                    }
                    Button("New playlist", systemImage: "plus") { playlistName = ""; newPlaylist = true }
                }
                if library.loading { ProgressView() }
                if !library.loading && library.tracks.isEmpty {
                    ContentUnavailableView("No music", systemImage: "music.note",
                        description: Text("Import an audio file to start listening."))
                }
                if showingGroups {
                    ForEach(groups, id: \.self) { group in
                        Button { selectedGroup = group } label: {
                            VStack(alignment: .leading) {
                                Text(group.name).foregroundStyle(.primary)
                                if !group.subtitle.isEmpty { Text(group.subtitle).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                } else {
                ForEach(visibleTracks, id: \.id) { track in
                    Button { library.play(track, in: visibleTracks) } label: {
                        HStack {
                            Image(systemName: library.current?.id == track.id ? "waveform" : (library.favorites.contains(track.id) ? "heart.fill" : "music.note"))
                                .frame(width: 30)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading) {
                                Text(track.title).foregroundStyle(.primary).lineLimit(1)
                                let detail = [track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · ")
                                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            }
                        }
                    }
                    .disabled(library.loading)
                    .contextMenu {
                        Button("Delete imported copy", role: .destructive) { deletingTrack = track }
                        Button(library.favorites.contains(track.id) ? "Remove favorite" : "Favorite", systemImage: "heart") {
                            Task { await library.toggleFavorite(track) }
                        }
                        Button("Play next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                            library.enqueue(track, next: true)
                        }.disabled(!library.canEnqueue(track))
                        Button("Add to queue", systemImage: "text.append") {
                            library.enqueue(track, next: false)
                        }.disabled(!library.canEnqueue(track))
                        if let selectedPlaylist {
                            Button("Move up", systemImage: "arrow.up") {
                                Task { await library.editPlaylists { try movePlaylistTrack(directory: $0, playlistId: selectedPlaylist, trackId: track.id, direction: -1) } }
                            }.disabled(!query.isEmpty)
                            Button("Move down", systemImage: "arrow.down") {
                                Task { await library.editPlaylists { try movePlaylistTrack(directory: $0, playlistId: selectedPlaylist, trackId: track.id, direction: 1) } }
                            }.disabled(!query.isEmpty)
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
            .alert("Rename playlist", isPresented: Binding(get: { renamingPlaylist != nil }, set: { if !$0 { renamingPlaylist = nil } })) {
                TextField("Name", text: $playlistName)
                Button("Save") {
                    guard let playlist = renamingPlaylist else { return }
                    let name = playlistName
                    Task { await library.editPlaylists { try renamePlaylist(directory: $0, playlistId: playlist.id, name: name) } }
                }.disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete imported copy?", isPresented: Binding(get: { deletingTrack != nil }, set: { if !$0 { deletingTrack = nil } }), titleVisibility: .visible, presenting: deletingTrack) { track in
                Button("Delete", role: .destructive) { Task { await library.deleteTrack(track) } }
            } message: { track in
                Text("Remove \(track.title) from the library, favorites and playlists? Your original file will not be deleted. Remove it from the playback queue first.")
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
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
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
