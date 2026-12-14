import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import Combine
import MediaPlayer
import UIKit

@main
struct SonoraApp: App {
    @StateObject private var library = Library()
    var body: some Scene {
        WindowGroup {
            LibraryView(library: library)
                .task { await library.load() }
        }
    }
}

struct PlaybackEntry {
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: Double
    let gainMilli: UInt32
    let url: URL
    let remote: Bool
    let remoteSource: RemoteSource?
    let youtubeSource: YoutubeSource?

    struct YoutubeSource {
        let account: ServiceAccount
        let link: ServiceLink
    }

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
        gainMilli = track.gainMilli
        url = URL(fileURLWithPath: track.path)
        remote = false
        remoteSource = nil
        youtubeSource = nil
    }

    init(radio station: MobileRadioStation, url: URL) {
        id = "remote:radio:" + UUID().uuidString
        title = station.name
        artist = String(localized: "Internet radio")
        album = ""
        duration = 0
        gainMilli = 1000
        self.url = url
        remote = true
        remoteSource = nil
        youtubeSource = nil
    }

    init(remote track: RemoteTrack, url: URL, session: ServerSession) {
        id = "remote:" + UUID().uuidString
        title = track.title
        artist = track.artist
        album = track.album
        duration = Double(track.durationMs) / 1000
        gainMilli = 1000
        self.url = url
        remote = true
        remoteSource = RemoteSource(session: session, track: track)
        youtubeSource = nil
    }

    init(youtube link: ServiceLink, account: ServiceAccount) {
        id = "remote:youtube:" + UUID().uuidString
        title = link.title
        artist = link.subtitle
        album = ""
        duration = 0
        gainMilli = 1000
        url = URL(string: "sonora-youtube://track/\(UUID().uuidString).m4a")!
        remote = true
        remoteSource = nil
        youtubeSource = YoutubeSource(account: account, link: link)
    }
}

@MainActor
final class Library: NSObject, ObservableObject {
    @Published private(set) var tracks: [LocalTrack] = []
    @Published private(set) var recentIDs: [String] = []
    private var lastRecent: String?
    @Published private(set) var favorites: Set<String> = []
    @Published private(set) var playlists: [LocalPlaylist] = []
    @Published private(set) var current: PlaybackEntry?
    @Published private(set) var playing = false
    @Published private(set) var replayGain = UserDefaults.standard.bool(forKey: "sonora.replayGain")
    @Published private(set) var duration = 0.0
    @Published var position = 0.0
    @Published private(set) var loading = true
    @Published var failure: String?
    @Published private(set) var details: TrackDetails?
    @Published private(set) var artwork: UIImage?
    @Published private(set) var currentTheme: ArtworkTheme?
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
    private var youtubeLoader: YoutubeResourceLoader?
    private var controlObservation: NSKeyValueObservation?
    private var ended = false
    private var directory: URL?
    var artworkDirectory: String? { directory?.path }
    private var loadingLibrary = false
    @Published private(set) var queue: [PlaybackEntry] = []
    @Published private(set) var index: Int?
    private let snapshotWriter = DispatchQueue(label: "sonora.playback.snapshot", qos: .utility)
    private var lastSnapshot: PlaybackSnapshot?
    private var hasSubmittedSnapshot = false
    private var snapshotRevision: UInt64 = 0
    private var snapshotRetry: Task<Void, Never>?
    private var snapshotFailures = 0
    private var pendingPosition: Double?
    private var seekInFlight = false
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
            Task { @MainActor in
                self?.updateNowPlaying()
                self?.recordRecentPlayback()
            }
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
        snapshotRetry?.cancel()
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

    private func recordRecentPlayback() {
        guard player.timeControlStatus == .playing, let directory, let track = current, !track.remote,
              lastRecent != track.id else { return }
        lastRecent = track.id
        let id = track.id
        snapshotWriter.async { [weak self] in
            if let ids = try? recordRecent(directory: directory.path, trackId: id) {
                Task { @MainActor [weak self] in self?.recentIDs = ids }
            }
        }
    }

    func clearRecentPlayback() {
        guard let directory else { return }
        snapshotWriter.async { [weak self] in
            do {
                try clearRecents(directory: directory.path)
                Task { @MainActor [weak self] in self?.recentIDs = [] }
            } catch {
                Task { @MainActor [weak self] in self?.failure = "Could not clear recent playback." }
            }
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
        snapshotRevision &+= 1
        let revision = snapshotRevision
        snapshotRetry?.cancel()
        let value = snapshot
        snapshotWriter.async { [weak self] in
            do {
                try savePlaybackSnapshot(directory: directory.path, snapshot: value)
                Task { @MainActor [weak self] in
                    guard let self, self.snapshotRevision == revision else { return }
                    self.snapshotFailures = 0
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.snapshotRevision == revision else { return }
                    self.hasSubmittedSnapshot = false
                    self.snapshotFailures = min(self.snapshotFailures + 1, 6)
                    let delay = UInt64(1 << (self.snapshotFailures - 1)) * 1_000_000_000
                    self.snapshotRetry = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: delay)
                        guard !Task.isCancelled, let self, self.snapshotRevision == revision else { return }
                        self.persistSnapshot()
                    }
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
        currentTheme = nil
        onlineDetails = nil
        onlineStatus = nil
        guard let track = current else { return }
        let directory = self.directory
        let id = track.id
        detailTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> TrackDetails? in
                if let source = track.youtubeSource {
                    let art = source.link.artworkUrl.flatMap { try? serviceArtwork(address: $0) } ?? Data()
                    return TrackDetails(artwork: art, synced: [], plain: "")
                }
                if let source = track.remoteSource {
                    return try? source.session.trackDetails(track: source.track)
                }
                guard !track.remote, let directory else { return nil }
                return try? localTrackDetails(directory: directory.path, trackId: id)
            }.value
            guard !Task.isCancelled, let self, self.current?.id == id, let result else { return }
            let (image, theme) = await Task.detached(priority: .utility) {
                let image = CoverDecoder.decode(Data(result.artwork))
                return (image, ArtworkThemeDecoder.decode(image))
            }.value
            guard !Task.isCancelled, self.current?.id == id else { return }
            self.details = result
            self.artwork = image
            self.currentTheme = theme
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
            var override = directoryOverride
            #if DEBUG && targetEnvironment(simulator)
            if override == nil && VisualFixture.enabled {
                print("SonoraStartup: fixture begin")
                override = try await Task.detached(priority: .userInitiated) { try VisualFixture.make() }.value
                print("SonoraStartup: fixture complete")
            }
            #endif
            if let override { folder = override }
            else {
                folder = try FileManager.default.url(for: .applicationSupportDirectory,
                    in: .userDomainMask, appropriateFor: nil, create: true)
                    .appendingPathComponent("Sonora", isDirectory: true)
            }
            #if DEBUG
            print("SonoraStartup: library read begin")
            #endif
            let rows = try await Task.detached(priority: .userInitiated) {
                _ = try initializeLibrary(directory: folder.path)
                return (try listLocalTracks(directory: folder.path), try listPlaylists(directory: folder.path), try? loadPlaybackSnapshot(directory: folder.path), try listFavoriteIds(directory: folder.path), try listRecentIds(directory: folder.path))
            }.value
            #if DEBUG
            print("SonoraStartup: library read complete, songs=\(rows.0.count)")
            #endif
            directory = folder
            tracks = rows.0
            playlists = rows.1
            favorites = Set(rows.3)
            recentIDs = rows.4
            if current == nil, let snapshot = rows.2 { restoreSnapshot(snapshot) }
            else if current != nil { persistSnapshot() }
        } catch { failure = error.localizedDescription }
    }

    func addDownloadedTrack(_ track: LocalTrack) {
        tracks.removeAll { $0.id == track.id }
        tracks.append(track)
        tracks.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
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
        youtubeLoader = nil
        queue = []
        originalQueue = []
        index = nil
        current = nil
        lastRecent = nil
        pendingPosition = nil
        seekInFlight = false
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

    func setReplayGain(_ enabled: Bool) {
        replayGain = enabled
        UserDefaults.standard.set(enabled, forKey: "sonora.replayGain")
        applyNormalization()
    }
    private func applyNormalization() {
        player.volume = replayGain ? Float(min(1000,current?.gainMilli ?? 1000))/1000 : 1
    }

    private func open(at selected: Int, autoplay: Bool = true, start: Double = 0) {
        guard queue.indices.contains(selected) else { return }
        let track = queue[selected]
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            if autoplay { try AVAudioSession.sharedInstance().setActive(true) }
            player.pause()
            itemObservation = nil
            let item: AVPlayerItem
            if let source = track.youtubeSource {
                let loader = YoutubeResourceLoader(account: source.account, link: source.link)
                youtubeLoader = loader
                item = loader.item(url: track.url)
            } else {
                youtubeLoader = nil
                item = AVPlayerItem(url: track.url)
            }
            player.replaceCurrentItem(with: item)
            index = selected
            current = track
            applyNormalization()
            refreshDetails()
            duration = track.duration
            let initial = start.isFinite ? max(0, min(start, track.duration > 0 ? max(0, track.duration - 0.01) : start)) : 0
            seekInFlight = false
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
            failure = track.youtubeSource != nil ? "YouTube Music playback failed. Check the Cookie account and track availability." : (track.remote ? "Unable to start server playback." : error.localizedDescription)
        }
    }

    private func playbackFailed(id: ObjectIdentifier) {
        guard let item = player.currentItem, ObjectIdentifier(item) == id else { return }
        player.pause()
        playing = false
        seekGeneration &+= 1
        pendingPosition = nil
        seekInFlight = false
        failure = current?.youtubeSource != nil ? "YouTube Music playback failed. Check the Cookie account and track availability." : (current?.remote == true ? "Server playback failed." : "Unable to play this audio file.")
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
            performPendingSeek()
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
                playing = true
                if ended {
                    position = 0
                    seek()
                } else if pendingPosition == nil { player.play() }
                else { performPendingSeek() }
            } catch { failure = "Unable to activate playback." }
        }
        position = currentTime
        updateNowPlaying()
        persistSnapshot()
    }

    // A single pending target is authoritative until AVPlayer completes the
    // exact seek. Periodic checkpoints cannot replace it with the old clock.
    private func performPendingSeek() {
        guard let item = player.currentItem, item.status == .readyToPlay,
              let target = pendingPosition, !seekInFlight else { return }
        seekInFlight = true
        let generation = seekGeneration
        let id = ObjectIdentifier(item)
        let time = max(0, min(target, duration > 0 ? max(0, duration - 0.01) : target))
        player.pause()
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] success in
            Task { @MainActor in
                guard let self, let item = self.player.currentItem, ObjectIdentifier(item) == id,
                      self.seekGeneration == generation else { return }
                self.seekInFlight = false
                self.pendingPosition = nil
                if success {
                    self.position = time
                    self.persistSnapshot(positionOverride: time)
                } else {
                    self.position = self.currentTime
                    self.persistSnapshot()
                    self.failure = "Could not seek to the requested position."
                }
                if self.playing { self.player.play() }
                self.updateNowPlaying()
            }
        }
    }

    func seek() {
        guard position.isFinite, duration.isFinite, duration > 0,
              let item = player.currentItem, item.status != .failed else { return }
        let target = max(0, min(position, max(0, duration - 0.01)))
        ended = false
        seekGeneration &+= 1
        seekInFlight = false
        pendingPosition = target
        item.cancelPendingSeeks()
        position = target
        persistSnapshot(positionOverride: target)
        performPendingSeek()
        updateNowPlaying()
    }

    // The tests inspect the decoder's actual time rather than the optimistic UI value.
    var nativePlaybackPosition: Double { player.currentTime().seconds }
    var isSeekPending: Bool { pendingPosition != nil }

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
        // Publishing an unchanged zero every tick invalidates the entire
        // library while its startup task is running (and while paused).
        if !seeking && !isExpandedSeeking {
            let next = duration > 0 ? min(currentTime, duration) : 0
            if abs(next - position) > 0.001 { position = next }
        }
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

private struct LibraryWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 320
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct LibraryView: View {
    @ObservedObject var library: Library
    @StateObject private var remote = RemoteLibrary()
    @StateObject private var serviceAccounts = ServiceAccountsModel()
    @StateObject private var spotify = SpotifyRemoteModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showRemote = false
    @State private var showServices = false
    @State private var showRadio = false
    @State private var showSettings = false
    @State private var showQueueSidebar = false
    @State private var showQueueSheet = false
    @State private var clearHistory = false
    @AppStorage("sonora.appearance") private var appearance = "System"
    @AppStorage("sonora.iconPack") private var iconPack = "lucide"
    @AppStorage("sonora.adaptiveTheme") private var adaptiveTheme = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.colorScheme) private var colorScheme
    @State private var showPlayer = false
    @State private var importing = false
    @State private var query = ""
    @State private var browse = "Home"
    @State private var pageHistory: [String] = []
    @State private var streamingSource: PublicProvider?
    @State private var localOnly = false
    @State private var serviceLink: ServiceLink?
    @State private var spotifyLink: ServiceLink?
    @State private var spotifyExpanded = false
    @AppStorage("sonora.spotify.clientID") private var spotifyClientID = ""
    private var includeLocal: Bool { streamingSource == nil }
    private var connectedProviders: [PublicProvider] {
        [.youtube, .spotify].filter { serviceAccounts.sessions[$0] != nil }
    }
    private var streamProviders: [PublicProvider] {
        connectedProviders.filter { !localOnly && (streamingSource == nil || streamingSource == $0) }
    }
    private var supportsStreaming: Bool {
        ["Home","Songs","Favorites","Playlists","Albums","Search"].contains(browse)
            && selectedPlaylist == nil && selectedGroup == nil
    }

    @State private var selectedGroup: LibraryGroup?
    @State private var libraryWidth: CGFloat = 320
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
    private struct GroupCard: Identifiable {
        var id: LibraryGroup { group }
        let group: LibraryGroup
        let firstID: String?
        let count: Int
    }
    private func groupCards(_ tracks: [LocalTrack], key: (LocalTrack) -> LibraryGroup) -> [GroupCard] {
        Dictionary(grouping: tracks, by: key).map { group, rows in
            GroupCard(group: group, firstID: rows.first?.id, count: rows.count)
        }.sorted { $0.group.name.localizedCaseInsensitiveCompare($1.group.name) == .orderedAscending }
    }
    private var groups: [GroupCard] { groupCards(visibleTracks, key: groupKey) }
    private var homeAlbums: [GroupCard] {
        Array(groupCards(library.tracks.filter { !$0.album.isEmpty }) {
            LibraryGroup(name: $0.album, subtitle: $0.albumArtist.isEmpty ? "Unknown artist" : $0.albumArtist)
        }.prefix(12))
    }
    private var homeRecent: [LocalTrack] {
        let byID = Dictionary(uniqueKeysWithValues: library.tracks.map { ($0.id,$0) })
        return Array(library.recentIDs.compactMap { byID[$0] }.prefix(6))
    }

    private func groupCard(_ card: GroupCard, size: CGFloat = 148, artist: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                LocalCover(directory: library.artworkDirectory, trackID: card.firstID, size: size)
                    .clipShape(RoundedRectangle(cornerRadius: artist ? size/2 : 8))
                Text(card.group.name).font(.subheadline.weight(.semibold)).lineLimit(1).foregroundStyle(palette.foreground)
                Text([card.group.subtitle, "\(card.count) songs"].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(palette.muted).lineLimit(1)
            }.frame(width: size, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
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
        let base: [LocalTrack]
        if browse == "Recents" {
            let byID = Dictionary(uniqueKeysWithValues: library.tracks.map { ($0.id,$0) })
            base = library.recentIDs.compactMap { byID[$0] }
        } else {
            base = library.playlists.first(where: { $0.id == selectedPlaylist }).map { library.songs(in: $0) } ?? library.tracks
        }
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

    private var preset: ThemePreset? { SonoraPresets.all.first { "preset:" + $0.id == appearance } }
    private var effectiveDark: Bool { preset?.dark ?? (appearance == "Dark" || (appearance != "Light" && colorScheme == .dark)) }
    private var artworkColors: AdaptiveColors? {
        if let preset { return preset.colors }
        guard adaptiveTheme, let theme = library.currentTheme else { return nil }
        return effectiveDark ? theme.dark : theme.light
    }
    private var palette: SonoraPalette { SonoraPalette(dark: effectiveDark, adaptive: artworkColors) }
    private var isLibraryPage: Bool { !["Home","Search","Services","Recents"].contains(browse) }
    private var pageTitle: String {
        if let group = selectedGroup { return group.name }
        if let id = selectedPlaylist, let playlist = library.playlists.first(where: { $0.id == id }) { return playlist.name }
        return NSLocalizedString(browse, comment: "Library page")
    }
    private func closeSpotify() {
        spotify.pause()
        if spotify.busy { spotify.disconnect() }
        spotifyLink = nil
        spotifyExpanded = false
    }

    private func openStreaming(_ link: ServiceLink, context: [ServiceLink] = []) {
        if link.provider == .spotify {
            guard !spotify.busy else { return }
            library.setPlaying(false)
            spotifyLink = link
            spotify.authorize(clientID: spotifyClientID, link: link, pauseNative: { library.setPlaying(false) })
        } else {
            guard let account = serviceAccounts.sessions[.youtube], account.supportsYoutubePlayback() else {
                library.failure = "Connect a YouTube Music Cookie account first."
                showRemote = true
                return
            }
            closeSpotify()
            var seen = Set<String>()
            let rows = (context.isEmpty ? [link] : context).filter {
                $0.provider == .youtube && $0.kind == "video" && seen.insert($0.id).inserted
            }
            guard !rows.isEmpty else {
                library.failure = "Open the collection and select a song."
                return
            }
            let selected = rows.firstIndex(where: { $0.id == link.id }) ?? 0
            library.playRemote(rows.map { PlaybackEntry(youtube: $0, account: account) }, at: selected)
        }
    }

    private func navigate(_ page: String) {
        if browse != page {
            pageHistory.append(browse)
            if pageHistory.count > 32 { pageHistory.removeFirst() }
        }
        selectedPlaylist = nil
        selectedGroup = nil
        browse = page
        if !["Home","Songs","Favorites","Playlists","Albums","Search"].contains(page) {
            streamingSource = nil; localOnly = false
        }
        if page != "Search" { query = "" }
    }
    private var canGoBack: Bool { !pageHistory.isEmpty || selectedGroup != nil || selectedPlaylist != nil }
    private func goBack() {
        if selectedGroup != nil || selectedPlaylist != nil {
            selectedGroup = nil; selectedPlaylist = nil; query = ""
        } else if let previous = pageHistory.popLast() {
            browse = previous; query = ""; streamingSource = nil; localOnly = false
        }
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) { SonoraIcon(name: "brand", size: 25); Text("Sonora").font(.headline) }
                    .padding(12)
                SonoraNavButton(title: "Home", icon: "house", selected: browse == "Home") { navigate("Home") }
                SonoraNavButton(title: "Search", icon: "search", selected: browse == "Search") { navigate("Search") }
                SonoraNavButton(title: "Recents", icon: "history", selected: browse == "Recents") { navigate("Recents") }
                Text("Library").font(.caption.weight(.semibold)).foregroundStyle(palette.muted).padding(.top, 16).padding(.leading, 12)
                ForEach(["Songs","Albums","Artists","Favorites","Playlists"], id: \.self) { page in
                    SonoraNavButton(title: page, icon: ["Songs":"music","Albums":"disc-3","Artists":"user-round","Favorites":"heart","Playlists":"list-music"][page] ?? "music",
                        selected: browse == page && selectedPlaylist == nil) { navigate(page) }
                        .accessibilityIdentifier("sidebar-\(page.lowercased())")
                }
                HStack {
                    Text("Playlists").font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                    Spacer()
                    Button { playlistName = ""; newPlaylist = true } label: { SonoraIcon(name: "plus", size: 16) }.accessibilityLabel("New playlist")
                }.padding(.horizontal,12).padding(.top,16)
                ForEach(library.playlists, id: \.id) { playlist in
                    SonoraNavButton(title: playlist.name, icon: "list-music", selected: selectedPlaylist == playlist.id, localize: false) {
                        navigate("Songs"); streamingSource = nil; selectedPlaylist = playlist.id
                    }
                }
                SonoraNavButton(title: "Services", icon: "radio", selected: browse == "Services") { navigate("Services") }
                SonoraNavButton(title: "Settings", icon: "settings", selected: false) { showSettings = true }
            }.padding(8)
        }.frame(width: 210).background(palette.sidebar)
    }

    private var libraryList: some View {
            List {
                if browse == "Search" || (isLibraryPage && browse != "Library") || browse == "Recents" {
                    HStack(spacing: 10) {
                        SonoraIcon(name: "search").foregroundStyle(palette.muted)
                        TextField("Search music", text: $query)
                            .autocorrectionDisabled()
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).accessibilityLabel("Clear")
                        }
                    }
                }
                if browse == "Library" {
                    Section {
                        ForEach(["Songs","Albums","Artists","Favorites","Playlists","Recents"], id: \.self) { page in
                            let icon = ["Songs":"music","Albums":"disc-3","Artists":"user-round","Favorites":"heart","Playlists":"list-music","Recents":"history"][page] ?? "music"
                            Button { navigate(page) } label: {
                                HStack {
                                    SonoraIcon(name: icon)
                                    Text(LocalizedStringKey(page))
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityIdentifier("library-\(page.lowercased())")
                        }
                    }
                }
                if supportsStreaming && !connectedProviders.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            Button("All sources") { streamingSource = nil; localOnly = false }
                                .buttonStyle(.bordered).tint(includeLocal && !localOnly ? Color.accentColor : .secondary)
                            Button("Local") { streamingSource = nil; localOnly = true }
                                .buttonStyle(.bordered).tint(localOnly ? Color.accentColor : .secondary)
                            ForEach(connectedProviders, id: \.self) { provider in
                                Button(streamingProviderName(provider)) { streamingSource = provider; localOnly = false }
                                    .buttonStyle(.bordered).tint(streamingSource == provider ? Color.accentColor : .secondary)
                            }
                        }
                    }.scrollIndicators(.hidden)
                }
                if browse == "Home", !serviceAccounts.restoring.isEmpty, connectedProviders.isEmpty {
                    ProgressView()
                }
                if browse == "Home", !serviceAccounts.restoreFailed.isEmpty {
                    Button("Saved account could not reconnect. Try again or sign in.") { showRemote = true }
                }
                if browse == "Home", !library.loading, library.tracks.isEmpty, connectedProviders.isEmpty, serviceAccounts.restoring.isEmpty {
                    Section {
                        Text("Import music to start listening.").foregroundStyle(.secondary)
                        Button("Connect a music service") { showRemote = true }
                    }
                }
                if supportsStreaming {
                    ForEach(streamProviders, id: \.self) { provider in
                        if let account = serviceAccounts.sessions[provider] {
                            StreamingWorkspace(provider: provider, session: account, page: browse, query: query,
                                onPlay: { link, rows in openStreaming(link, context: rows) },
                                onManage: { showRemote = true },
                                onBrowse: { page in streamingSource = provider; localOnly = false; navigate(page) })
                                .id("\(ObjectIdentifier(account)):\(browse)")
                        }
                    }
                }
                if includeLocal && browse == "Home", !library.tracks.isEmpty {
                    let picks = Array((homeRecent + Array(library.tracks.prefix(8))).reduce(into: [LocalTrack]()) { result, track in
                        if !result.contains(where: { $0.id == track.id }) { result.append(track) }
                    }.prefix(6))
                    Section {
                        ForEach(picks, id: \.id) { track in
                            Button { library.play(track, in: picks) } label: {
                                HStack(spacing: 12) {
                                    LocalCover(directory: library.artworkDirectory, trackID: track.id, size: 44)
                                    VStack(alignment: .leading) {
                                        Text(track.title).foregroundStyle(.primary).lineLimit(1)
                                        Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    SonoraIcon(name: "play-filled")
                                }
                            }.buttonStyle(.plain)
                        }
                    } header: {
                        HStack {
                            Text("Quick picks").accessibilityIdentifier("home-music")
                            Spacer()
                            Button("See all") { navigate("Songs") }
                        }
                    }
                }
                if includeLocal && browse == "Home", !homeAlbums.isEmpty {
                    Section {
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 16) {
                                ForEach(homeAlbums) { card in
                                    groupCard(card) { navigate("Albums"); selectedGroup = card.group }
                                }
                            }
                        }.scrollIndicators(.hidden)
                    } header: {
                        HStack {
                            Text("Albums")
                            Spacer()
                            Button("See all") { navigate("Albums") }
                        }
                    }
                }
                if includeLocal && browse == "Home", !homeRecent.isEmpty {
                    Section("Recently played") {
                        ForEach(homeRecent, id: \.id) { track in
                            Button { library.play(track, in: homeRecent) } label: {
                                HStack(spacing: 12) {
                                    LocalCover(directory: library.artworkDirectory, trackID: track.id, size: 40)
                                    VStack(alignment: .leading) {
                                        Text(track.title).foregroundStyle(palette.foreground)
                                        Text(track.artist).font(.caption).foregroundStyle(palette.muted)
                                    }
                                }
                            }
                        }
                    }
                }
                if browse == "Services" {
                    Section("Streaming") {
                        Button { showServices = true } label: { Label("YouTube / Spotify", systemImage: "play.rectangle") }
                        Button { showRadio = true } label: { Label("Internet radio", systemImage: "radio") }
                        Button { showRemote = true } label: { Label("Subsonic · Jellyfin · Plex", systemImage: "server.rack") }
                    }
                }
                if includeLocal && (browse == "Playlists" || selectedPlaylist != nil || browse == "Home") {
                Section("Playlists") {
                    Button { selectedPlaylist = nil; browse = "Songs"; selectedGroup = nil } label: {
                        Label("All songs", systemImage: selectedPlaylist == nil ? "checkmark.circle.fill" : "music.note.list")
                    }
                    ForEach(library.playlists, id: \.id) { playlist in
                        Button { navigate("Songs"); streamingSource = nil; selectedPlaylist = playlist.id } label: {
                            Label(playlist.name, systemImage: selectedPlaylist == playlist.id ? "checkmark.circle.fill" : "music.note.list")
                        }
                         .swipeActions {
                            Button("Delete", role: .destructive) { deletingPlaylist = playlist }
                            Button("Rename") { playlistName = playlist.name; renamingPlaylist = playlist }.tint(Color.accentColor)
                        }
                    }
                    Button("New playlist", systemImage: "plus") { playlistName = ""; newPlaylist = true }
                }
                }
                if browse == "Recents" {
                    HStack {
                        Text("Recently played").font(.headline)
                        Spacer()
                        Button("Clear") { clearHistory = true }.disabled(library.recentIDs.isEmpty)
                    }
                    if library.recentIDs.isEmpty { Text("No recent local playback.").foregroundStyle(.secondary) }
                }
                if includeLocal && !["Services","Playlists","Home","Library"].contains(browse) {
                if library.loading { ProgressView() }
                if !library.loading && library.tracks.isEmpty && streamProviders.isEmpty {
                    ContentUnavailableView("No music", systemImage: "music.note",
                        description: Text("Import an audio file to start listening."))
                }
                if let selectedGroup, browse == "Albums" {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 18) {
                            LocalCover(directory: library.artworkDirectory, trackID: visibleTracks.first?.id, size: 120)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Album").font(.caption).foregroundStyle(palette.muted)
                                Text(selectedGroup.name).font(.title.bold())
                                Text(selectedGroup.subtitle).font(.subheadline).foregroundStyle(palette.muted)
                                Text("\(visibleTracks.count) songs").font(.caption).foregroundStyle(palette.muted)
                            }
                        }
                        Button { if let first = visibleTracks.first { library.play(first, in: visibleTracks) } } label: {
                            Label("Play", systemImage: "play.fill")
                        }.buttonStyle(.borderedProminent).disabled(visibleTracks.isEmpty)
                    }.padding(.vertical, 10)
                }
                if showingGroups {
                    // Break rows into small groups so List virtualizes them even
                    // for a large library; match the upstream 130–190pt cards.
                    let columns = max(1, Int((libraryWidth + 16) / 146))
                    let size = max(100, min(190, (libraryWidth - CGFloat(columns - 1) * 16) / CGFloat(columns)))
                    let cards = groups
                    ForEach(Array(stride(from: 0, to: cards.count, by: columns)), id: \.self) { start in
                        HStack(alignment: .top, spacing: 16) {
                            ForEach(Array(cards[start..<min(start + columns,cards.count)])) { card in
                                groupCard(card, size: size, artist: browse == "Artists") { selectedGroup = card.group }
                            }
                            Spacer(minLength: 0)
                        }.listRowSeparator(.hidden)
                    }
                } else {
                ForEach(visibleTracks, id: \.id) { track in
                    Button { library.play(track, in: visibleTracks) } label: {
                        HStack {
                            ZStack {
                                LocalCover(directory: library.artworkDirectory, trackID: track.id, size: 40)
                                if library.current?.id == track.id {
                                    RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.45))
                                    SonoraIcon(name: "brand").foregroundStyle(.white)
                                }
                            }.frame(width: 40,height: 40)
                            VStack(alignment: .leading) {
                                HStack(spacing: 6) {
                                    Text(track.title).foregroundStyle(.primary).lineLimit(1)
                                    if library.favorites.contains(track.id) { SonoraIcon(name: "heart-filled", size: 13) }
                                }
                                let detail = [track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · ")
                                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(palette.muted).lineLimit(1) }
                            }
                            Spacer(minLength: 8)
                            let seconds = track.durationMs / 1000
                            Text(String(format: "%d:%02d", Int(seconds / 60), Int(seconds % 60)))
                                .font(.caption.monospacedDigit()).foregroundStyle(palette.muted)
                        }
                    }
                    .listRowBackground(library.current?.id == track.id ? palette.selected : palette.background)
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
            }
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: LibraryWidthKey.self, value: proxy.size.width)
                }
            }
            .onPreferenceChange(LibraryWidthKey.self) { width in
                if width > 100 { libraryWidth = width - 40 }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(palette.background)
    }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                if sizeClass == .regular { sidebar; Divider() }
                libraryList.id("\(browse):\(selectedPlaylist ?? ""):\(selectedGroup?.name ?? "")")
                if sizeClass == .regular && showQueueSidebar {
                    Divider()
                    QueueSidebar(library: library, onClose: { showQueueSidebar = false })
                }
            }
            .background(palette.background)
            .tint(palette.accent)
            .navigationTitle(pageTitle)
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("Clear recent playback?", isPresented: $clearHistory) {
                Button("Clear", role: .destructive) { library.clearRecentPlayback() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Your music library is not affected.") }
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
                if canGoBack {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button(action: goBack) { SonoraIcon(name: "chevron-left") }.accessibilityLabel("Back")
                    }
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        if sizeClass == .regular { showQueueSidebar.toggle() }
                        else { showQueueSheet = true }
                    } label: { SonoraIcon(name: "panel-right-open") }.accessibilityLabel("Queue")
                    Button { showSettings = true } label: { SonoraIcon(name: "settings") }.accessibilityLabel("Settings")
                    Button { showRemote = true } label: { SonoraIcon(name: "radio") }.accessibilityLabel("Music servers")
                    Button("Import", systemImage: "plus") { importing = true }.disabled(library.loading)
                }
            }
            .sheet(isPresented: $showRemote) {
                RemoteLibraryView(model: remote, library: library, accounts: serviceAccounts, spotify: spotify, onLibrary: { provider in
                    showRemote = false
                    streamingSource = provider; localOnly = false; navigate("Home")
                }, onPlay: { link in
                    showRemote = false
                    openStreaming(link)
                })
            }
            .sheet(isPresented: $showQueueSheet) { PlayingQueueView(library: library) }
            .sheet(isPresented: $showRadio) {
                if let directory = library.artworkDirectory {
                    RadioStationsView(directory: directory) { station in
                        guard let url = URL(string: station.address), url.scheme == "https" else { return }
                        library.playRemote([PlaybackEntry(radio: station, url: url)], at: 0)
                        showRadio = false
                    }
                }
            }
            .sheet(isPresented: $showServices, onDismiss: { serviceLink = nil }) {
                StreamingServices(pauseNative: { library.setPlaying(false) }, spotify: spotify, initialLink: serviceLink,
                    onYoutubePlay: { link in showServices = false; openStreaming(link) })
            }
            .onChange(of: connectedProviders) { _, providers in
                if let streamingSource, !providers.contains(streamingSource) { self.streamingSource = nil }
            }
            .sheet(isPresented: $showSettings) {
                NavigationStack {
                    List {
                        Section("Appearance") {
                            Picker("Theme", selection: $appearance) {
                                ForEach(["System","Light","Dark"], id: \.self) { Text(LocalizedStringKey($0)).tag($0) }
                                ForEach(SonoraPresets.all, id: \.id) { item in Text(item.name).tag("preset:" + item.id) }
                            }
                            Picker("Icon pack", selection: $iconPack) {
                                Text("Lucide").tag("lucide")
                                Text("Iconoir").tag("iconoir")
                                Text("Remix").tag("remix")
                                Text("Solar").tag("solar")
                            }
                            Toggle("Adaptive artwork theme", isOn: $adaptiveTheme).disabled(preset != nil)
                            Text("Liquid Glass on iOS 26 and later").foregroundStyle(.secondary)
                        }
                        Section("Playback") {
                            Toggle("ReplayGain normalization", isOn: Binding(get: { library.replayGain }, set: { library.setReplayGain($0) }))
                            Text("Uses local file ReplayGain tags to reduce loud tracks; never boosts quiet tracks.").font(.caption).foregroundStyle(.secondary)
                        }
                        Section("Sources") {
                            Button("Music servers") { showSettings = false; showRemote = true }
                            Button("YouTube / Spotify") { showSettings = false; showServices = true }
                        }
                        Section("About") { Text("Sonora Mobile").font(.headline); Text("Core " + mobileCoreVersion()).font(.caption) }
                    }.navigationTitle("Settings").toolbar { Button("Done") { showSettings = false } }
                }
            }
            .fullScreenCover(isPresented: $showPlayer) { NowPlayingView(library: library) }
            .fullScreenCover(isPresented: $spotifyExpanded) {
                NavigationStack {
                    if let link = spotifyLink {
                        VStack {
                            Spacer()
                            SpotifyWorkspacePlayer(link: link, remote: spotify, expanded: true, onExpand: {},
                                onRetry: { openStreaming(link) }, onDismiss: closeSpotify)
                            Spacer()
                        }.padding()
                        .navigationTitle("Now playing")
                        .toolbar { Button("Done") { spotifyExpanded = false } }
                    }
                }
            }
            .onChange(of: library.playing) { _, playing in
                if playing && spotifyLink != nil { closeSpotify() }
            }
            .onChange(of: serviceAccounts.sessions[.youtube].map { ObjectIdentifier($0) }) { _, currentAccount in
                if let source = library.current?.youtubeSource, ObjectIdentifier(source.account) != currentAccount {
                    library.stopAndClearQueue()
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 6) {
                VStack(spacing: 8) {
                    playerControls
                    if sizeClass != .regular { SonoraCompactNav(selection: browse, action: navigate) }
                }.padding(.horizontal, 12).padding(.bottom, 4)
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let source): Task { await library.importAudio(source) }
                case .failure(let error): library.failure = error.localizedDescription
                }
            }
            .onReceive(tick) { _ in library.update(seeking: seeking) }
            .alert("Sonora", isPresented: Binding(get: { library.failure != nil }, set: { if !$0 { library.failure = nil } })) {
                Button("OK", role: .cancel) { library.failure = nil }
            } message: { Text(library.failure ?? "") }
        }
            .task { await serviceAccounts.restore(.youtube) }
            .task { await serviceAccounts.restore(.spotify) }
            .onOpenURL { spotify.handleURL($0) }
            .onChange(of: scenePhase) { _, phase in spotify.phaseChanged(phase) }
            .environment(\.sonoraArtworkColors, artworkColors)
            .environment(\.sonoraIconPack, iconPack)
            .preferredColorScheme(appearance == "System" ? nil : (effectiveDark ? .dark : .light))
    }

    @ViewBuilder private var playerControls: some View {
        if let link = spotifyLink {
            SpotifyWorkspacePlayer(link: link, remote: spotify, expanded: false,
                onExpand: { spotifyExpanded = true }, onRetry: { openStreaming(link) }, onDismiss: closeSpotify)
        } else if let track = library.current {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Button { showPlayer = true } label: {
                        HStack(spacing: 10) {
                            CoverArtwork(image: library.artwork).frame(width: 42, height: 42)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(track.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text(track.artist).font(.caption).foregroundStyle(palette.muted).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Open now playing").accessibilityIdentifier("mini-player-open")
                    Button { library.previous() } label: { SonoraIcon(name: "skip-back") }
                        .frame(width: 40,height: 44).accessibilityLabel("Previous")
                    Button { library.toggle() } label: { SonoraIcon(name: library.playing ? "pause-filled" : "play-filled", size: 26) }
                        .frame(width: 44,height: 44).accessibilityLabel(library.playing ? "Pause" : "Play")
                    Button { library.next() } label: { SonoraIcon(name: "skip-forward") }
                        .frame(width: 40,height: 44).accessibilityLabel("Next").disabled(!library.hasNext)
                }.buttonStyle(.plain)
                Slider(value: $library.position, in: 0...max(library.duration, 1), onEditingChanged: {
                    seeking = $0
                    if !$0 { library.seek() }
                }).disabled(library.duration <= 0)
                    .accessibilityLabel("Playback position")
            }.padding(.horizontal, 12).padding(.vertical, 8)
                .foregroundStyle(palette.foreground).tint(palette.accent)
                .sonoraGlass(radius: 24)
        }
    }
}
