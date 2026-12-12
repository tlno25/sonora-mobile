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
    @Published private(set) var busy = false
    @Published var failure: String?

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
            tracks = try await Task.detached { try session.search(query: text) }.value
        } catch { failure = "Search failed. Check your server connection." }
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
        tracks = []
        password = ""
        failure = nil
    }
}

struct RemoteLibraryView: View {
    @ObservedObject var model: RemoteLibrary
    @ObservedObject var library: Library
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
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
            }
            .task { await model.refreshSavedAccount() }
            .navigationTitle("Music server")
            .toolbar { Button("Done") { dismiss() }.disabled(model.busy) }
            .interactiveDismissDisabled(model.busy)
        }
    }
}
