import SwiftUI
import SpotifyiOS

/// Official Spotify App Remote, separate from AVPlayer and the local queue.
/// The provider owns the actual audio session, entitlements, and playback restrictions.
@MainActor
final class SpotifyRemoteModel: NSObject, ObservableObject, SPTAppRemoteDelegate, SPTAppRemotePlayerStateDelegate {
    static let redirect = URL(string: "sonora-mobile://spotify-callback")!
    @Published private(set) var busy = false
    @Published private(set) var connected = false
    @Published private(set) var state: SPTAppRemotePlayerState?
    @Published private(set) var message: String?
    private var remote: SPTAppRemote?
    private var awaitingAuthorization = false
    private var connecting = false
    private var wantsConnection = false
    private var timeout: Task<Void, Never>?

    func authorize(clientID: String, link: ServiceLink, pauseNative: () -> Void) {
        guard !busy, link.provider == .spotify else { return }
        if connected, let player = remote?.playerAPI {
            pauseNative()
            player.play("spotify:\(link.kind):\(link.id)", callback: callback)
            return
        }
        guard clientID.range(of: "^[a-fA-F0-9]{32}$", options: .regularExpression) != nil else {
            message = "Enter your registered Spotify Client ID."
            return
        }
        disconnect()
        let configuration = SPTConfiguration(clientID: clientID, redirectURL: Self.redirect)
        let instance = SPTAppRemote(configuration: configuration, logLevel: .none)
        remote = instance
        instance.delegate = self
        busy = true
        wantsConnection = true
        awaitingAuthorization = true
        message = nil
        pauseNative()
        instance.authorizeAndPlayURI("spotify:\(link.kind):\(link.id)") { [weak self, weak instance] installed in
            Task { @MainActor in
                guard let self, let instance, self.remote === instance else { return }
                if !installed {
                    self.disconnect()
                    self.message = "Install the Spotify app and sign in first."
                }
            }
        }
        startTimeout(instance)
    }

    func handleURL(_ url: URL) {
        guard awaitingAuthorization, let remote,
              url.scheme == Self.redirect.scheme, url.host == Self.redirect.host,
              url.path == Self.redirect.path else { return }
        awaitingAuthorization = false
        let values = remote.authorizationParameters(from: url)
        guard let token = values?[SPTAppRemoteAccessTokenKey], !token.isEmpty else {
            disconnect()
            message = "Spotify authorization failed. Check the registered app and redirect URI."
            return
        }
        // Keep credentials only in the SDK instance for this foreground session.
        remote.connectionParameters.accessToken = token
        if UIApplication.shared.applicationState == .active { connectIfReady() }
    }

    func phaseChanged(_ phase: ScenePhase) {
        guard let remote, wantsConnection else { return }
        if phase == .active {
            connectIfReady()
        } else if phase == .background && remote.isConnected {
            remote.disconnect()
            state = nil
            connected = false
        }
    }

    private func connectIfReady() {
        guard let remote, wantsConnection, !awaitingAuthorization, !connecting,
              !remote.isConnected, remote.connectionParameters.accessToken != nil else { return }
        connecting = true
        busy = true
        remote.connect()
        startTimeout(remote)
    }

    private func startTimeout(_ instance: SPTAppRemote) {
        timeout?.cancel()
        timeout = Task { [weak self, weak instance] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard !Task.isCancelled, let self, let instance, self.remote === instance, self.busy else { return }
            self.disconnect()
            self.message = "Spotify connection timed out. Try again."
        }
    }

    nonisolated func appRemoteDidEstablishConnection(_ appRemote: SPTAppRemote) {
        Task { @MainActor [weak self] in self?.didConnect(appRemote) }
    }
    private func didConnect(_ appRemote: SPTAppRemote) {
        guard remote === appRemote else { return }
        timeout?.cancel()
        connecting = false
        busy = false
        connected = true
        message = nil
        appRemote.playerAPI?.delegate = self
        appRemote.playerAPI?.subscribe(toPlayerState: { [weak self] _, error in
            if error != nil { Task { @MainActor in self?.message = "Spotify player state is unavailable." } }
        })
    }

    nonisolated func appRemote(_ appRemote: SPTAppRemote, didFailConnectionAttemptWithError error: Error?) {
        Task { @MainActor [weak self] in self?.didFail(appRemote) }
    }
    private func didFail(_ appRemote: SPTAppRemote) {
        guard remote === appRemote else { return }
        disconnect()
        message = "Spotify connection failed. Check your Client ID and registered bundle identifier."
    }

    nonisolated func appRemote(_ appRemote: SPTAppRemote, didDisconnectWithError error: Error?) {
        let failed = error != nil
        Task { @MainActor [weak self] in self?.didDisconnect(appRemote, failed: failed) }
    }
    private func didDisconnect(_ appRemote: SPTAppRemote, failed: Bool) {
        guard remote === appRemote else { return }
        connecting = false
        connected = false
        busy = false
        state = nil
        if failed { message = "Spotify controller disconnected." }
    }

    nonisolated func playerStateDidChange(_ playerState: SPTAppRemotePlayerState) {
        Task { @MainActor [weak self] in
            guard let self, self.connected, self.remote?.isConnected == true else { return }
            self.state = playerState
        }
    }

    nonisolated private func callback(_ result: Any?, _ error: Error?) {
        if error != nil {
            Task { @MainActor [weak self] in
                self?.message = "Spotify rejected the playback action."
            }
        }
    }

    func pause() { remote?.playerAPI?.pause(callback) }
    func seek(_ position: Int) {
        guard state?.playbackRestrictions.canSeek == true else { return }
        remote?.playerAPI?.seek(toPosition: position, callback: callback)
    }
    func toggle() {
        guard let state, let player = remote?.playerAPI else { return }
        if state.isPaused { player.resume(callback) } else { player.pause(callback) }
    }
    func previous() {
        guard state?.playbackRestrictions.canSkipPrevious == true else { return }
        remote?.playerAPI?.skip(toPrevious: callback)
    }
    func next() {
        guard state?.playbackRestrictions.canSkipNext == true else { return }
        remote?.playerAPI?.skip(toNext: callback)
    }

    func disconnect() {
        wantsConnection = false
        awaitingAuthorization = false
        connecting = false
        timeout?.cancel()
        timeout = nil
        let previous = remote
        remote = nil
        previous?.playerAPI?.delegate = nil
        previous?.delegate = nil
        previous?.disconnect()
        previous?.connectionParameters.accessToken = nil
        busy = false
        connected = false
        state = nil
    }
}

struct SpotifyRemoteControls: View {
    let link: ServiceLink
    @ObservedObject var remote: SpotifyRemoteModel
    let pauseNative: () -> Void
    @AppStorage("sonora.spotify.clientID") private var clientID = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            Text("Spotify App Remote").font(.headline)
            Text("Play with the installed Spotify app. A registered Client ID is required. Spotify handles audio, subscriptions and restrictions.")
                .font(.footnote).foregroundStyle(.secondary)
            if remote.connected {
                if let state = remote.state {
                    Text(state.track.name).font(.title3.weight(.semibold))
                    Text(state.track.artist.name).foregroundStyle(.secondary)
                    let duration = Double(state.track.duration)
                    if duration > 0 {
                        ProgressView(value: min(1,max(0,Double(state.playbackPosition)/duration)))
                            .accessibilityLabel("Spotify playback position")
                    }
                    HStack {
                        Spacer()
                        Button { remote.previous() } label: { SonoraIcon(name: "skip-back", size: 24) }
                            .disabled(!state.playbackRestrictions.canSkipPrevious).accessibilityLabel("Previous")
                        Spacer()
                        Button { remote.toggle() } label: {
                            SonoraIcon(name: state.isPaused ? "play-filled" : "pause-filled", size: 30)
                                .frame(width: 56,height: 48).sonoraGlass(radius: 24, interactive: true)
                        }.accessibilityLabel(state.isPaused ? "Play" : "Pause")
                        Spacer()
                        Button { remote.next() } label: { SonoraIcon(name: "skip-forward", size: 24) }
                            .disabled(!state.playbackRestrictions.canSkipNext).accessibilityLabel("Next")
                        Spacer()
                    }.buttonStyle(.plain)
                }
                Button("Disconnect controller") { remote.disconnect() }
            } else {
                TextField("Spotify Client ID", text: $clientID).textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(remote.busy)
                Text("Redirect URI: sonora-mobile://spotify-callback").font(.caption).textSelection(.enabled)
                Button(remote.busy ? "Connecting…" : "Connect and play on Spotify") {
                    remote.authorize(clientID: clientID.trimmingCharacters(in: .whitespacesAndNewlines), link: link, pauseNative: pauseNative)
                }.buttonStyle(.borderedProminent).disabled(remote.busy || clientID.count != 32)
                if remote.busy { Button("Cancel") { remote.disconnect() } }
            }
            if let message = remote.message { Text(message).foregroundStyle(.secondary).font(.caption) }
        }
    }
}


/// A persistent transport surface; the official Spotify app still owns audio.
struct SpotifyWorkspacePlayer: View {
    let link: ServiceLink
    @ObservedObject var remote: SpotifyRemoteModel
    let expanded: Bool
    let onExpand: () -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void
    @State private var position: Double = 0
    @State private var seeking = false
    private let tick = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    private var title: String { remote.state?.track.name ?? link.title }
    private var artist: String { remote.state?.track.artist.name ?? link.subtitle }
    private var duration: Double { Double(remote.state?.track.duration ?? 0) }
    private var coverMatches: Bool {
        guard let state = remote.state else { return true }
        return state.track.uri == "spotify:\(link.kind):\(link.id)"
    }
    private func artwork(_ size: CGFloat) -> some View {
        Group {
            if coverMatches { StreamingCover(link: link, size: size) }
            else { CoverArtwork(image: nil).frame(width: size, height: size) }
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            if expanded {
                artwork(200)
                Text(title).font(.title2.bold()).lineLimit(2)
                Text(artist).foregroundStyle(.secondary)
                Text("Spotify").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                if !expanded {
                    Button(action: onExpand) {
                        HStack(spacing: 8) {
                            artwork(44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text([artist, "Spotify"].filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                    }.buttonStyle(.plain).accessibilityLabel("Open now playing")
                }
                if let state = remote.state, remote.connected {
                    Button { remote.previous() } label: { SonoraIcon(name: "skip-back") }
                        .disabled(!state.playbackRestrictions.canSkipPrevious).accessibilityLabel("Previous")
                    Button { remote.toggle() } label: {
                        SonoraIcon(name: state.isPaused ? "play-filled" : "pause-filled", size: 26)
                    }.accessibilityLabel(state.isPaused ? "Play" : "Pause")
                    Button { remote.next() } label: { SonoraIcon(name: "skip-forward") }
                        .disabled(!state.playbackRestrictions.canSkipNext).accessibilityLabel("Next")
                } else if remote.busy {
                    ProgressView()
                } else {
                    Button("Play", action: onRetry)
                }
                Button(action: onDismiss) { Image(systemName: "xmark") }.accessibilityLabel("Close")
            }.buttonStyle(.plain)
            if duration > 0 {
                Slider(value: $position, in: 0...max(duration, 1), onEditingChanged: { editing in
                    seeking = editing
                    if !editing { remote.seek(Int(position)) }
                }).disabled(remote.state?.playbackRestrictions.canSeek != true)
                    .accessibilityLabel("Playback position")
            }
            if let message = remote.message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(10)
        .sonoraGlass(radius: 24)
        .onReceive(tick) { _ in
            guard !seeking, let state = remote.state else { return }
            if state.isPaused { position = min(duration, Double(state.playbackPosition)) }
            else { position = min(duration, max(Double(state.playbackPosition), position + 250)) }
        }
        .onReceive(remote.$state) { state in
            if !seeking { position = Double(state?.playbackPosition ?? 0) }
        }
    }
}
