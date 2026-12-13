import SwiftUI
import AuthenticationServices
import UIKit

@MainActor
final class ServiceAccountsModel: ObservableObject {
    @Published var sessions: [PublicProvider: ServiceAccount] = [:]
}

/// System browser authorization. No provider password is collected by Sonora.
@MainActor
private final class AccountBrowser: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    private var browser: ASWebAuthenticationSession?
    func start(_ authorization: ServiceAuthorization, completion: @escaping (Result<String, Error>) -> Void) {
        guard let url = URL(string: authorization.authorizationUrl()) else {
            completion(.failure(URLError(.badURL))); return
        }
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: authorization.callbackScheme()) { [weak self] url, error in
            Task { @MainActor in
                self?.browser = nil
                if let url { completion(.success(url.absoluteString)) }
                else { completion(.failure(error ?? URLError(.cancelled))) }
            }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        browser = session
        if !session.start() { browser = nil; completion(.failure(URLError(.cannotConnectToHost))) }
    }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }
    func cancel() { browser?.cancel(); browser = nil }
}

struct ServiceAccountView: View {
    let provider: PublicProvider
    @ObservedObject var accounts: ServiceAccountsModel
    @ObservedObject var spotify: SpotifyRemoteModel
    let pauseNative: () -> Void
    @StateObject private var browser = AccountBrowser()
    @AppStorage("sonora.spotify.clientID") private var spotifyClient = ""
    @AppStorage("sonora.google.clientID") private var googleClient = ""
    @State private var cookie = ""
    @State private var index = 0
    @State private var busy = false
    @State private var failure: String?
    @State private var query = ""
    @State private var kind = AccountBrowse.favorites
    @State private var parent: ServiceLink?
    @State private var results: [ServiceLink] = []
    @State private var next: String?
    @State private var loaded = false
    @State private var selected: ServiceLink?
    private var session: ServiceAccount? { accounts.sessions[provider] }
    private var title: String { provider == .youtube ? "YouTube Music" : "Spotify" }

    var body: some View {
        List {
            if let session {
                Section {
                    Text(session.accountName()).font(.headline)
                    Button("Disconnect", role: .destructive) {
                        accounts.sessions.removeValue(forKey: provider)
                        results = []; next = nil; parent = nil; loaded = false
                    }.disabled(busy)
                }
                Section("Library") {
                    HStack {
                        Button("Liked songs") { Task { await browse(.favorites) } }
                            .buttonStyle(.bordered).disabled(busy)
                        Button("Playlists") { Task { await browse(.playlists) } }
                            .buttonStyle(.bordered).disabled(busy)
                    }
                    TextField("Search music", text: $query).submitLabel(.search)
                        .onSubmit { Task { await browse(.search) } }
                    Button("Search") { Task { await browse(.search) } }.disabled(busy || query.isEmpty)
                    if let parent {
                        Button { Task { await browse(.playlists) } } label: { Label(parent.title, systemImage: "chevron.left") }.disabled(busy)
                    }
                }
                Section("Results") {
                    ForEach(Array(results.enumerated()), id: \.offset) { _, row in
                        Button {
                            if row.kind == "playlist" { Task { await browse(.playlistItems, collection: row) } }
                            else { pauseNative(); selected = row }
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(row.title).foregroundStyle(.primary).lineLimit(2)
                                    Text(row.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: row.kind == "playlist" ? "chevron.right" : "play.circle")
                            }
                        }.disabled(busy)
                    }
                    if loaded && results.isEmpty { Text("No items.").foregroundStyle(.secondary) }
                    if next != nil {
                        Button("Load more") { Task { await browse(kind, collection: parent, append: true) } }.disabled(busy)
                    }
                }
            } else if provider == .youtube {
                Section("Google") {
                    TextField("Google iOS OAuth Client ID", text: $googleClient)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Sign in with Google") { Task { await signIn(googleClient) } }
                        .disabled(busy || googleClient.isEmpty)
                    Text("Use an iOS OAuth client registered for this app and enable YouTube Data API. Google sign-in opens the system browser.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("YouTube Music Cookie") {
                    SecureField("Cookie", text: $cookie).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Stepper("Google account index: \(index)", value: $index, in: 0...7)
                    Button("Connect with Cookie") { Task { await connectCookie() } }.disabled(busy || cookie.isEmpty)
                    Text("Paste a Cookie header from your own signed-in YouTube Music session. It is kept in memory only. Never share it with anyone.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Section("Spotify") {
                    TextField("Spotify Client ID", text: $spotifyClient)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Sign in to Spotify") { Task { await signIn(spotifyClient) } }.disabled(busy || spotifyClient.count != 32)
                    Text("Register sonora-mobile://account/spotify for library authorization and sonora-mobile://spotify-callback for App Remote playback.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if busy { ProgressView() }
            if let failure { Text(failure).foregroundStyle(.red) }
        }
        .navigationTitle(title)
        .sheet(isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
            if let selected {
                StreamingServices(pauseNative: pauseNative, spotify: spotify, initialLink: selected)
            }
        }
        .onDisappear { if busy { browser.cancel() } }
        .onAppear {
            if googleClient.isEmpty, let configured = Bundle.main.object(forInfoDictionaryKey: "SonoraGoogleClientID") as? String {
                googleClient = configured
            }
        }
    }

    private func connected(_ account: ServiceAccount) {
        accounts.sessions[provider] = account
        loaded = false; results = []; parent = nil; next = nil
    }
    private func signIn(_ client: String) async {
        guard !busy else { return }
        busy = true; failure = nil
        do {
            let provider = provider
            let authorization = try await Task.detached {
                try beginServiceAuthorization(provider: provider, clientId: client.trimmingCharacters(in: .whitespacesAndNewlines))
            }.value
            browser.start(authorization) { result in
                Task { @MainActor in
                    defer { busy = false }
                    do {
                        let callback = try result.get()
                        connected(try await Task.detached { try authorization.finish(callback: callback) }.value)
                    } catch { failure = "Could not sign in. Check the registered client, authorization and API settings." }
                }
            }
        } catch {
            busy = false
            failure = "Enter a registered OAuth Client ID."
        }
    }
    private func connectCookie() async {
        guard !busy else { return }
        busy = true; failure = nil
        let value = cookie, account = UInt32(index)
        cookie = ""
        defer { busy = false }
        do { connected(try await Task.detached { try connectYoutubeCookie(cookie: value, accountIndex: account) }.value) }
        catch { failure = "YouTube Music did not accept this session. Check your Cookie and account index." }
    }
    private func browse(_ kind: AccountBrowse, collection: ServiceLink? = nil, append: Bool = false) async {
        guard let session, !busy else { return }
        busy = true; failure = nil
        defer { busy = false }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let cursor = append ? next : nil
        let id = collection?.id ?? ""
        do {
            let page = try await Task.detached { try session.browse(kind: kind, query: text, parent: id, cursor: cursor) }.value
            if append {
                var seen = Set(results.map { $0.kind + ":" + $0.id })
                results += page.items.filter { seen.insert($0.kind + ":" + $0.id).inserted }
            } else { results = page.items }
            self.kind = kind; parent = collection; next = page.next; loaded = true
        } catch { failure = "Could not load the account library. Reconnect or check API permissions." }
    }
}
