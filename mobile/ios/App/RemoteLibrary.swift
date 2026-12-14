import SwiftUI
import Foundation

@MainActor
final class RemoteLibrary: ObservableObject {
    @Published var provider: ServerKind = .subsonic
    @Published var server = ""

    private static func kind(_ value: String?) -> ServerKind {
        switch value { case "jellyfin": return .jellyfin; case "plex": return .plex; default: return .subsonic }
    }
    private var providerName: String {
        switch provider { case .jellyfin: return "jellyfin"; case .plex: return "plex"; case .subsonic: return "subsonic" }
    }
    @Published var username = ""
    @Published var password = ""
    @Published var query = ""
    @Published var rememberAccount = false
    @Published private(set) var savedAccount = false
    @Published private(set) var credentialStoreAvailable = true
    @Published private(set) var session: ServerSession?
    @Published private(set) var tracks: [RemoteTrack] = []
    @Published private(set) var collections: [RemoteCollection] = []
    @Published private(set) var browseKind: BrowseKind?
    @Published private(set) var parents: [RemoteCollection] = []
    @Published private(set) var nextCursor: UInt32?
    @Published private var cursors: [UInt32] = [0]
    var hasPreviousPage: Bool { cursors.count > 1 }
    var pageNumber: Int { cursors.count }
    @Published private(set) var busy = false
    @Published var failure: String?
    @Published private(set) var notice: String?

    func refreshSavedAccount() async {
        do {
            savedAccount = try await Task.detached { try ServerCredentialStore.hasSaved() }.value
            credentialStoreAvailable = true
        } catch { credentialStoreAvailable = false }
    }

    func connect() async {
        guard !busy else { return }
        busy = true
        failure = nil
        defer { busy = false }
        let credentials = ServerCredentials(server: server.trimmingCharacters(in: .whitespacesAndNewlines), username: username, password: password, provider: providerName)
        let remember = rememberAccount
        let kind = provider
        password = ""
        do {
            session = try await Task.detached {
                try connectServer(kind: kind, server: credentials.server, username: credentials.username, password: credentials.password)
            }.value
        } catch {
            failure = "Could not connect. Check the server address, certificate and credentials."
            return
        }
        do {
            try await Task.detached {
                if remember { try ServerCredentialStore.save(credentials) }
                else { try ServerCredentialStore.forget() }
            }.value
        } catch {
            if remember || savedAccount { failure = "Connected, but the saved account could not be updated." }
        }
        await refreshSavedAccount()
    }

    func reconnect() async {
        guard !busy else { return }
        busy = true
        failure = nil
        defer { busy = false }
        do {
            guard let credentials = try await Task.detached(operation: { try ServerCredentialStore.read() }).value else {
                savedAccount = false
                return
            }
            let kind = Self.kind(credentials.provider)
            provider = kind
            server = credentials.server
            username = credentials.username
            rememberAccount = true
            session = try await Task.detached {
                try connectServer(kind: kind, server: credentials.server, username: credentials.username, password: credentials.password)
            }.value
        } catch { failure = "Unable to reconnect. Check the saved account and server connection." }
    }

    func forgetSaved() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await Task.detached { try ServerCredentialStore.forget() }.value
            savedAccount = false
            rememberAccount = false
        } catch { failure = "Unable to remove the saved account." }
    }

    func search() async {
        guard let session, !busy else { return }
        busy = true
        failure = nil
        defer { busy = false }
        let text = query
        do {
            let result = try await Task.detached { try session.search(query: text) }.value
            resetBrowse()
            tracks = result
        } catch { failure = "Search failed. Check your server connection." }
    }

    private func resetBrowse() {
        collections = []
        browseKind = nil
        parents = []
        nextCursor = nil
        cursors = [0]
    }

    private func loadPage(_ kind: BrowseKind, path: [RemoteCollection], pages: [UInt32]) async {
        guard let session, !busy, let cursor = pages.last else { return }
        busy = true
        failure = nil
        defer { busy = false }
        do {
            let parent = path.last
            let page = try await Task.detached { try session.browseLibrary(kind: kind, parent: parent, cursor: cursor) }.value
            collections = page.collections
            tracks = page.tracks
            browseKind = kind
            parents = path
            cursors = pages
            nextCursor = page.next
        } catch { failure = "Could not load the server library." }
    }
    func browse(_ kind: BrowseKind) async { await loadPage(kind, path: [], pages: [0]) }
    func open(_ collection: RemoteCollection) async {
        guard let kind = browseKind else { return }
        await loadPage(kind, path: parents + [collection], pages: [0])
    }
    func back() async {
        guard let kind = browseKind, !parents.isEmpty else { return }
        await loadPage(kind, path: Array(parents.dropLast()), pages: [0])
    }
    func nextPage() async {
        guard let kind = browseKind, let nextCursor, !cursors.contains(nextCursor) else { return }
        await loadPage(kind, path: parents, pages: cursors + [nextCursor])
    }
    func previousPage() async {
        guard let kind = browseKind, hasPreviousPage else { return }
        await loadPage(kind, path: parents, pages: Array(cursors.dropLast()))
    }
    func favorite(_ track: RemoteTrack, saved: Bool) async {
        guard let session, !busy else { return }
        busy = true
        failure = nil
        defer { busy = false }
        do {
            try await Task.detached { try session.setTrackFavorite(id: track.id, saved: saved) }.value
            if !saved && browseKind == .favorites { tracks.removeAll { $0.id == track.id } }
        } catch { failure = "Could not update server favorite." }
    }

    func download(_ track: RemoteTrack, directory: String) async -> LocalTrack? {
        guard let session, !busy else { return nil }
        busy = true
        failure = nil
        notice = nil
        defer { busy = false }
        do {
            let added = try await Task.detached { try session.downloadTrack(directory: directory, track: track) }.value
            notice = "Saved to local library: " + added.title
            return added
        } catch {
            failure = "Could not save offline audio. Check the server connection and available storage."
            return nil
        }
    }

    func prepare() async -> [PlaybackEntry]? {
        guard let session, !busy else { return nil }
        busy = true
        failure = nil
        defer { busy = false }
        let rows = tracks
        do {
            return try await Task.detached {
                try rows.map { track in
                    let text = try session.streamUrl(id: track.id)
                    guard let url = URL(string: text), url.scheme == "https" else {
                        throw URLError(.badURL)
                    }
                    return PlaybackEntry(remote: track, url: url, session: session)
                }
            }.value
        } catch {
            failure = "Unable to prepare the stream."
            return nil
        }
    }

    func disconnect() {
        guard !busy else { return }
        session = nil
        resetBrowse()
        notice = nil
        tracks = []
        password = ""
        failure = nil
    }
}

struct RemoteLibraryView: View {
    @ObservedObject var model: RemoteLibrary
    @ObservedObject var library: Library
    @ObservedObject var accounts: ServiceAccountsModel
    @ObservedObject var spotify: SpotifyRemoteModel
    let onLibrary: (PublicProvider) -> Void
    let onPlay: (ServiceLink) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var downloadTarget: RemoteTrack?

    private func label(_ kind: BrowseKind) -> String {
        switch kind {
        case .songs: return "Songs"
        case .albums: return "Albums"
        case .artists: return "Artists"
        case .playlists: return "Playlists"
        case .favorites: return "Favorites"
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Streaming services") {
                    NavigationLink {
                        ServiceAccountView(provider: .youtube, accounts: accounts, spotify: spotify, pauseNative: { library.setPlaying(false) }, onLibrary: { onLibrary(.youtube) }, onPlay: onPlay)
                    } label: {
                        HStack {
                            Text("YouTube Music")
                            Spacer()
                            if accounts.sessions[.youtube] != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary) }
                        }
                    }
                    NavigationLink {
                        ServiceAccountView(provider: .spotify, accounts: accounts, spotify: spotify, pauseNative: { library.setPlaying(false) }, onLibrary: { onLibrary(.spotify) }, onPlay: onPlay)
                    } label: {
                        HStack {
                            Text("Spotify")
                            Spacer()
                            if accounts.sessions[.spotify] != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary) }
                        }
                    }
                }
                if model.session == nil {
                    if model.savedAccount {
                        Section("Saved account") {
                            Button("Reconnect saved account") { Task { await model.reconnect() } }.disabled(model.busy)
                            Button("Forget saved account", role: .destructive) { Task { await model.forgetSaved() } }.disabled(model.busy)
                        }
                    }
                    Section("Server") {
                        Picker("Provider", selection: $model.provider) {
                            Text("Subsonic / Navidrome").tag(ServerKind.subsonic)
                            Text("Jellyfin").tag(ServerKind.jellyfin)
                            Text("Plex").tag(ServerKind.plex)
                        }.disabled(model.busy)
                        .onChange(of: model.provider) { _, _ in model.password = "" }
                        TextField("https://server.example", text: $model.server)
                            .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        if model.provider != .plex { TextField("Username", text: $model.username).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled() }
                        SecureField(model.provider == .plex ? "Plex access token" : "Password", text: $model.password).textContentType(.password)
                        Toggle("Remember account on this device", isOn: $model.rememberAccount)
                            .disabled(!model.credentialStoreAvailable)
                        Button("Connect") { Task { await model.connect() } }
                            .disabled(model.busy || model.server.isEmpty || (model.provider != .plex && model.username.isEmpty) || model.password.isEmpty)
                    }
                    Text(model.credentialStoreAvailable ? "Use your own HTTPS music server. Remembered accounts are stored in Keychain; otherwise credentials are kept in memory only." : "Keychain is unavailable. You can still connect for this session.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Section("Search") {
                        TextField("Search server", text: $model.query)
                            .submitLabel(.search).onSubmit { Task { await model.search() } }
                        Button("Search") { Task { await model.search() } }
                            .disabled(model.busy || model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Section("Browse library") {
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach([BrowseKind.songs,.albums,.artists,.playlists,.favorites], id: \.self) { kind in
                                    Button(LocalizedStringKey(label(kind))) { Task { await model.browse(kind) } }
                                        .buttonStyle(.bordered)
                                        .tint(model.browseKind == kind ? .accentColor : .secondary)
                                        .disabled(model.busy)
                                }
                            }
                        }.scrollIndicators(.hidden)
                        if let parent = model.parents.last {
                            Button { Task { await model.back() } } label: { Label(parent.title, systemImage: "chevron.left") }.disabled(model.busy)
                        }
                        if model.browseKind != nil {
                            HStack {
                                Button("Previous") { Task { await model.previousPage() } }.disabled(model.busy || !model.hasPreviousPage)
                                Spacer()
                                Text("Page \(model.pageNumber)").font(.caption)
                                Spacer()
                                Button("Next") { Task { await model.nextPage() } }.disabled(model.busy || model.nextCursor == nil)
                            }.buttonStyle(.borderless)
                        }
                        ForEach(Array(model.collections.enumerated()), id: \.offset) { _, item in
                            Button { Task { await model.open(item) } } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(item.title)
                                        if !item.subtitle.isEmpty { Text(item.subtitle).font(.caption).foregroundStyle(.secondary) }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }
                            }.disabled(model.busy)
                        }
                        if model.browseKind != nil && model.collections.isEmpty && model.tracks.isEmpty {
                            Text("No items on this page.").foregroundStyle(.secondary)
                        }
                    }
                    Section("Songs") {
                        ForEach(Array(model.tracks.enumerated()), id: \.offset) { index, track in
                            Button {
                                Task {
                                    guard let entries = await model.prepare() else { return }
                                    library.playRemote(entries, at: index)
                                    dismiss()
                                }
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(track.title)
                                    Text([track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }.disabled(model.busy)
                            .contextMenu {
                                Button("Favorite on server", systemImage: "heart") { Task { await model.favorite(track, saved: true) } }
                                Button("Remove server favorite", systemImage: "heart.slash") { Task { await model.favorite(track, saved: false) } }
                                Button("Save offline copy", systemImage: "arrow.down.circle") { downloadTarget = track }
                                    .disabled(library.artworkDirectory == nil)
                            }
                        }
                    }
                    if model.savedAccount {
                        Button("Forget saved account", role: .destructive) { Task { await model.forgetSaved() } }.disabled(model.busy)
                    }
                    Button("Disconnect", role: .destructive) {
                        library.disconnectRemote()
                        model.disconnect()
                    }.disabled(model.busy)
                }
                if model.busy { ProgressView() }
                if let failure = model.failure { Text(failure).foregroundStyle(.red) }
                if let notice = model.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            }
            .confirmationDialog("Save offline copy?", isPresented: Binding(get: { downloadTarget != nil }, set: { if !$0 { downloadTarget = nil } }),
                titleVisibility: .visible, presenting: downloadTarget) { track in
                    Button("Download") {
                        Task {
                            guard let directory = library.artworkDirectory,
                                  let added = await model.download(track, directory: directory) else { return }
                            library.addDownloadedTrack(added)
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("Download this song from your personal music server into the local library. Up to 256 MiB per song. Only save music you are authorized to keep.")
                }
            .task { await model.refreshSavedAccount() }
            .navigationTitle("Music server")
            .toolbar { Button("Done") { dismiss() }.disabled(model.busy) }
            .interactiveDismissDisabled(model.busy)
        }
    }
}
