import SwiftUI
import Foundation

@MainActor
final class RemoteLibrary: ObservableObject {
    @Published var server = ""
    @Published var username = ""
    @Published var password = ""
    @Published var query = ""
    @Published private(set) var session: SubsonicSession?
    @Published private(set) var tracks: [RemoteTrack] = []
    @Published private(set) var busy = false
    @Published var failure: String?

    func connect() async {
        guard !busy else { return }
        busy = true
        failure = nil
        defer { busy = false }
        let address = server, user = username, secret = password
        password = ""
        do {
            session = try await Task.detached {
                try connectSubsonic(server: address, username: user, password: secret)
            }.value
        } catch { failure = "Could not connect. Check the server address, certificate and credentials." }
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
                    return PlaybackEntry(remote: track, url: url)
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
                    Section("Server") {
                        TextField("https://server.example", text: $model.server)
                            .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("Username", text: $model.username).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Password", text: $model.password).textContentType(.password)
                        Button("Connect") { Task { await model.connect() } }
                            .disabled(model.busy || model.server.isEmpty || model.username.isEmpty || model.password.isEmpty)
                    }
                    Text("Use your own HTTPS music server. Credentials are kept in memory for this session only.")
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
                    Button("Disconnect", role: .destructive) {
                        library.disconnectRemote()
                        model.disconnect()
                    }.disabled(model.busy)
                }
                if model.busy { ProgressView() }
                if let failure = model.failure { Text(failure).foregroundStyle(.red) }
            }
            .navigationTitle("Subsonic")
            .toolbar { Button("Done") { dismiss() }.disabled(model.busy) }
            .interactiveDismissDisabled(model.busy)
        }
    }
}
