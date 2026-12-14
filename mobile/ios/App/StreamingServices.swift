import SwiftUI
import WebKit

struct StreamingServices: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    let pauseNative: () -> Void
    let onYoutubePlay: (ServiceLink) -> Void
    @ObservedObject var spotify: SpotifyRemoteModel
    @State private var preview = false
    @State private var input = ""
    @State private var query = ""
    @State private var apiKey = ""
    @State private var selected: ServiceLink?
    @State private var results: [ServiceLink] = []
    @State private var busy = false
    @State private var searchPlaylists = false
    @State private var error: String?

    init(pauseNative: @escaping () -> Void, spotify: SpotifyRemoteModel, initialLink: ServiceLink? = nil, onYoutubePlay: @escaping (ServiceLink) -> Void) {
        self.onYoutubePlay = onYoutubePlay
        self.pauseNative = pauseNative
        self.spotify = spotify
        _selected = State(initialValue: initialLink)
    }

    var body: some View {
        NavigationStack {
            if let link = selected {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(link.title).font(.title2.bold())
                        if !link.subtitle.isEmpty { Text(link.subtitle).foregroundStyle(.secondary) }
                        if link.provider == .youtube {
                            Button("Play") { onYoutubePlay(link) }.buttonStyle(.borderedProminent)
                            Text("YouTube Music uses the Sonora player. Connect a Cookie account in Music servers.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if preview {
                            if phase == .active {
                                EmbeddedService(link: link).id(link.embedUrl)
                                    .frame(height: link.provider == .youtube ? 260 : 380)
                            } else {
                                Text("Playback is stopped while this screen is inactive.")
                            }
                        }
                        if link.provider == .spotify {
                            Button(preview ? "Close preview" : "Open Spotify embed") { preview.toggle() }
                                .disabled(spotify.connected || spotify.busy)
                            if !preview {
                                SpotifyRemoteControls(link: link, remote: spotify, pauseNative: pauseNative)
                            }
                        }
                        Button("Open in official app or browser") {
                            if let url = URL(string: link.canonicalUrl) { openURL(url) }
                        }
                        Text("Playback uses the official provider player. Availability, previews and account restrictions are controlled by the service.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }.padding()
                }
                .navigationTitle("Now playing")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Back") { spotify.disconnect(); preview = false; selected = nil } } }
            } else {
                List {
                    Section("YouTube / YouTube Music · Spotify") {
                        TextField("Paste a YouTube or Spotify link", text: $input)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Open player") {
                            do { selected = try parseServiceLink(input: input); error = nil; pauseNative() }
                            catch { self.error = "Enter a valid YouTube or Spotify link." }
                        }.disabled(input.isEmpty)
                    }
                    Section("YouTube search") {
                        SecureField("Your YouTube Data API key (optional)", text: $apiKey)
                        TextField("Search music", text: $query)
                        Picker("Type", selection: $searchPlaylists) {
                            Text("Videos").tag(false)
                            Text("Playlists").tag(true)
                        }.pickerStyle(.segmented).disabled(busy)
                        Button("Search YouTube") { Task { await search() } }
                            .disabled(busy || apiKey.isEmpty || query.isEmpty)
                        Button("Search YouTube Music in browser") { browse(host: "music.youtube.com", path: "/search", queryName: "q") }.disabled(query.isEmpty)
                        Button("Search Spotify") {
                            var components = URLComponents()
                            components.scheme = "https"; components.host = "open.spotify.com"
                            components.path = "/search/" + query
                            if let url = components.url { pauseNative(); openURL(url) }
                        }.disabled(query.isEmpty)
                    }
                    if busy { ProgressView() }
                    if let error { Text(error).foregroundStyle(.red) }
                    Section("Results") {
                        ForEach(results, id: \.id) { link in
                            Button { selected = link; pauseNative() } label: {
                                VStack(alignment: .leading) {
                                    Text(link.title).foregroundStyle(.primary)
                                    Text(link.subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }.navigationTitle("Streaming services")
            }
        }
        .safeAreaInset(edge: .bottom) { Button("Done") { spotify.disconnect(); dismiss() }.padding(12) }
        .onDisappear { if selected?.provider == .spotify { spotify.disconnect() } }
    }

    private func browse(host: String, path: String, queryName: String) {
        var components = URLComponents()
        components.scheme = "https"; components.host = host; components.path = path
        components.queryItems = [URLQueryItem(name: queryName, value: query)]
        if let url = components.url { pauseNative(); openURL(url) }
    }

    private func search() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        let q = query, key = apiKey, playlists = searchPlaylists
        do {
            results = try await Task.detached { try (playlists ? searchYoutubePlaylists(query: q, apiKey: key) : searchYoutube(query: q, apiKey: key)) }.value
        } catch { self.error = "Search failed. Check API key and quota." }
    }
}

private struct EmbeddedService: UIViewRepresentable {
    let link: ServiceLink
    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if action.targetFrame?.isMainFrame == false { decisionHandler(.allow); return }
            guard let url = action.request.url, url.scheme == "https",
                  ["www.youtube.com", "open.spotify.com"].contains(url.host ?? "") else {
                decisionHandler(.cancel); return
            }
            decisionHandler(.allow)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = context.coordinator
        if let url = URL(string: link.embedUrl) {
            var request = URLRequest(url: url)
            if let id = Bundle.main.bundleIdentifier {
                request.setValue("https://" + id.lowercased(), forHTTPHeaderField: "Referer")
            }
            web.load(request)
        }
        return web
    }
    func updateUIView(_ web: WKWebView, context: Context) {}
    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.stopLoading()
        web.navigationDelegate = nil
        web.loadHTMLString("", baseURL: nil)
    }
}
