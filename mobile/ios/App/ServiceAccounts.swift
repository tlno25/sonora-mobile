import SwiftUI
import AuthenticationServices
import SafariServices
import UIKit

@MainActor
final class ServiceAccountsModel: ObservableObject {
    @Published var sessions: [PublicProvider: ServiceAccount] = [:]
    @Published private(set) var restoring: Set<PublicProvider> = []
    @Published private(set) var restoreFailed: Set<PublicProvider> = []
    private var attempted: Set<PublicProvider> = []

    func restore(_ provider: PublicProvider) async {
        guard sessions[provider] == nil, attempted.insert(provider).inserted else { return }
        restoring.insert(provider)
        defer { restoring.remove(provider) }
        let slot = provider == .youtube ? "streaming_youtube" : "streaming_spotify"
        do {
            let account = try await Task.detached { () -> ServiceAccount? in
                guard let credential = try ServerCredentialStore.read(slot: slot) else { return nil }
                if provider == .youtube, credential.provider == "youtube-cookie",
                   let index = UInt32(credential.username) {
                    return try connectYoutubeCookie(cookie: credential.password, accountIndex: index)
                }
                guard (provider == .youtube && credential.provider == "google-oauth")
                    || (provider == .spotify && credential.provider == "spotify-oauth") else { return nil }
                let account = try restoreServiceAuthorization(provider: provider, clientId: credential.server, refreshToken: credential.password)
                if let refresh = account.refreshCredential() {
                    try ServerCredentialStore.save(ServerCredentials(server: credential.server, username: credential.username,
                        password: refresh, provider: credential.provider), slot: slot)
                }
                return account
            }.value
            if Task.isCancelled { attempted.remove(provider); return }
            if sessions[provider] == nil, let account { sessions[provider] = account }
            restoreFailed.remove(provider)
        } catch { restoreFailed.insert(provider) }
    }
    func didConnect(_ provider: PublicProvider, account: ServiceAccount) {
        sessions[provider] = account
        restoreFailed.remove(provider)
    }
}

/// System browser authorization. No provider password is collected by Sonora.
@MainActor
private final class AccountBrowser: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    private var browser: ASWebAuthenticationSession?
    private var generation = UUID()
    func start(_ authorization: ServiceAuthorization, completion: @escaping (Result<String, Error>) -> Void) {
        guard browser == nil,
              let url = URL(string: authorization.authorizationUrl()), url.scheme == "https",
              ["accounts.google.com", "accounts.spotify.com"].contains(url.host ?? "") else {
            completion(.failure(URLError(.badURL))); return
        }
        let id = UUID()
        generation = id
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: authorization.callbackScheme()) { [weak self] url, error in
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                self.browser = nil
                self.generation = UUID()
                if let url { completion(.success(url.absoluteString)) }
                else { completion(.failure(error ?? URLError(.cancelled))) }
            }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        browser = session
        if !session.start() {
            generation = UUID()
            browser = nil
            completion(.failure(URLError(.cannotConnectToHost)))
        }
    }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }
    func cancel() {
        generation = UUID()
        browser?.cancel()
        browser = nil
    }
}

/// Provider website sign-in is deliberately separate from library authorization.
/// Safari owns the web session; Sonora cannot inspect its password or cookie store.
private struct ProviderSignInPage: UIViewControllerRepresentable {
    let url: URL
    @Binding var isPresented: Bool
    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let presented: Binding<Bool>
        init(_ presented: Binding<Bool>) { self.presented = presented }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            presented.wrappedValue = false
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator($isPresented) }
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.dismissButtonStyle = .done
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

struct ServiceAccountView: View {
    let provider: PublicProvider
    @ObservedObject var accounts: ServiceAccountsModel
    @ObservedObject var spotify: SpotifyRemoteModel
    let pauseNative: () -> Void
    let onLibrary: () -> Void
    let onPlay: (ServiceLink) -> Void
    @StateObject private var browser = AccountBrowser()
    @AppStorage("sonora.spotify.clientID") private var spotifyClient = ""
    @AppStorage("sonora.google.clientID") private var googleClient = ""
    @State private var cookie = ""
    @State private var index = 0
    @State private var busy = false
    @State private var failure: String?
    @State private var savedAccount = false
    @State private var rememberAccount = false
    @State private var query = ""
    @State private var kind = AccountBrowse.favorites
    @State private var parent: ServiceLink?
    @State private var results: [ServiceLink] = []
    @State private var next: String?
    @State private var loaded = false
    @State private var showGooglePage = false
    private var session: ServiceAccount? { accounts.sessions[provider] }
    private var title: String { provider == .youtube ? "YouTube Music" : "Spotify" }
    private var slot: String { provider == .youtube ? "streaming_youtube" : "streaming_spotify" }

    var body: some View {
        List {
            if accounts.restoring.contains(provider) {
                ProgressView("Restoring saved account…")
            } else if session == nil && savedAccount {
                Section("Saved account") {
                    if accounts.restoreFailed.contains(provider) {
                        Text("Saved account could not reconnect. Try again or sign in.").foregroundStyle(.secondary)
                    }
                    Button("Reconnect saved account") { Task { await reconnect() } }.disabled(busy)
                    Button("Forget saved account", role: .destructive) { Task { await forget() } }.disabled(busy)
                }
            }
            if let session {
                Section {
                    Text(session.accountName()).font(.headline)
                    Button("Open music library", action: onLibrary).disabled(busy)
                    if savedAccount {
                        Button("Forget saved account", role: .destructive) { Task { await forget() } }.disabled(busy)
                    }
                    Button("Disconnect", role: .destructive) {
                        Task { await disconnectAccount() }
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
                            else { onPlay(row) }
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
                    Toggle("Remember account on this device", isOn: $rememberAccount).disabled(busy)
                    Button("Sign in with Google") { Task { await signIn(googleClient) } }
                        .disabled(busy || googleClient.isEmpty)
                        .accessibilityIdentifier("google-browser-sign-in")
                    Text("Use an iOS OAuth client registered for this app and enable YouTube Data API. Google sign-in opens a secure authentication sheet.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Open Google sign-in page") { showGooglePage = true }
                        .disabled(busy).accessibilityIdentifier("google-website-sign-in")
                    Text("Website sign-in only. Return here and authorize Google access to connect your library. Browser cookies are not imported.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("YouTube Music Cookie") {
                    SecureField("Cookie", text: $cookie).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Stepper("Google account index: \(index)", value: $index, in: 0...7)
                    Toggle("Remember account on this device", isOn: $rememberAccount).disabled(busy)
                    Button("Connect with Cookie") { Task { await connectCookie() } }.disabled(busy || cookie.isEmpty)
                    Text("Paste a Cookie header from your own signed-in YouTube Music session. It is kept in memory unless you opt in to encrypted storage. Never share it with anyone.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Section("Spotify") {
                    TextField("Spotify Client ID", text: $spotifyClient)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Toggle("Remember account on this device", isOn: $rememberAccount).disabled(busy)
                    Button("Sign in using browser") { Task { await signIn(spotifyClient) } }.disabled(busy || spotifyClient.count != 32)
                        .accessibilityIdentifier("spotify-browser-sign-in")
                    Text("The official browser displays the provider’s login page. Sonora cannot read your browser passwords or cookies.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Register sonora-mobile://account/spotify for library authorization and sonora-mobile://spotify-callback for App Remote playback.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if busy { ProgressView() }
            if let failure { Text(failure).foregroundStyle(.red) }
        }
        .disabled(accounts.restoring.contains(provider))
        .navigationTitle(title)
        .sheet(isPresented: $showGooglePage) {
            if let url = URL(string: "https://accounts.google.com/ServiceLogin?ltmpl=music&service=youtube&passive=true&continue=https%3A%2F%2Fwww.youtube.com%2Fsignin%3Faction_handle_signin%3Dtrue%26next%3Dhttps%253A%252F%252Fmusic.youtube.com%252F") {
                ProviderSignInPage(url: url, isPresented: $showGooglePage).ignoresSafeArea()
            }
        }
        .onDisappear {
            // Ignore stale callbacks after navigation away, including a cancelled
            // sheet that returns after a subsequent authorization starts.
            if busy { browser.cancel(); busy = false }
        }
        .task {
            do {
                let path = slot
                savedAccount = try await Task.detached { try ServerCredentialStore.hasSaved(slot: path) }.value
                rememberAccount = savedAccount || provider == .youtube
            } catch { failure = "Could not read saved account." }
            if googleClient.isEmpty, let configured = Bundle.main.object(forInfoDictionaryKey: "SonoraGoogleClientID") as? String {
                googleClient = configured
            }
        }
    }

    private func connected(_ account: ServiceAccount) {
        accounts.didConnect(provider, account: account)
        loaded = false; results = []; parent = nil; next = nil
    }
    private func persist(_ credential: ServerCredentials?) async {
        let path = slot, keep = rememberAccount
        do {
            try await Task.detached {
                if keep, let credential { try ServerCredentialStore.save(credential, slot: path) }
                else { try ServerCredentialStore.forget(slot: path) }
            }.value
            savedAccount = keep && credential != nil
        } catch { failure = "Connected, but the saved account could not be updated." }
    }

    private func persistOAuth(_ account: ServiceAccount, client: String) async {
        guard let refresh = account.refreshCredential() else {
            if rememberAccount { failure = "The provider did not issue a refresh credential; this session is temporary." }
            else { await persist(nil) }
            return
        }
        await persist(ServerCredentials(server: client, username: "", password: refresh,
            provider: provider == .youtube ? "google-oauth" : "spotify-oauth"))
    }

    private func reconnect() async {
        guard !busy else { return }
        busy = true; failure = nil
        defer { busy = false }
        let path = slot, provider = provider
        do {
            guard let credential = try await Task.detached(operation: { try ServerCredentialStore.read(slot: path) }).value else {
                savedAccount = false
                return
            }
            let account = try await Task.detached {
                if provider == .youtube, credential.provider == "youtube-cookie",
                   let index = UInt32(credential.username) {
                    return try connectYoutubeCookie(cookie: credential.password, accountIndex: index)
                }
                guard (provider == .youtube && credential.provider == "google-oauth")
                    || (provider == .spotify && credential.provider == "spotify-oauth") else {
                    throw URLError(.userAuthenticationRequired)
                }
                return try restoreServiceAuthorization(provider: provider, clientId: credential.server, refreshToken: credential.password)
            }.value
            rememberAccount = true
            connected(account)
            if credential.provider != "youtube-cookie" {
                if provider == .youtube { googleClient = credential.server } else { spotifyClient = credential.server }
                await persistOAuth(account, client: credential.server)
            }
        } catch { failure = "Could not reconnect. Sign in again if the saved account has expired." }
    }

    private func disconnectAccount() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let path = slot
        do {
            try await Task.detached { try ServerCredentialStore.forget(slot: path) }.value
            savedAccount = false
            accounts.sessions.removeValue(forKey: provider)
            results = []; next = nil; parent = nil; loaded = false
        } catch { failure = "Could not remove saved account." }
    }

    private func forget() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let path = slot
        do {
            try await Task.detached { try ServerCredentialStore.forget(slot: path) }.value
            savedAccount = false; rememberAccount = false
        } catch { failure = "Could not remove saved account." }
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
                        let account = try await Task.detached { try authorization.finish(callback: callback) }.value
                        connected(account)
                        await persistOAuth(account, client: client.trimmingCharacters(in: .whitespacesAndNewlines))
                    } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                        failure = String(localized: "Sign-in was cancelled or expired. Try again.")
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
        do {
            connected(try await Task.detached { try connectYoutubeCookie(cookie: value, accountIndex: account) }.value)
            await persist(ServerCredentials(server: "", username: String(account), password: value, provider: "youtube-cookie"))
        }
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
            if savedAccount && rememberAccount && session.refreshCredential() != nil {
                await persistOAuth(session, client: provider == .youtube ? googleClient : spotifyClient)
            }
        } catch { failure = "Could not load the account library. Reconnect or check API permissions." }
    }
}
