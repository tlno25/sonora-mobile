import SwiftUI
import UIKit

private enum StreamingArtworkCache {
    static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()
    static let loader: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .utility
        return queue
    }()
    static func image(_ address: String) async -> UIImage? {
        let key = address as NSString
        if let cached = images.object(forKey: key) { return cached }
        return await withCheckedContinuation { continuation in
            loader.addOperation {
                if let cached = images.object(forKey: key) {
                    continuation.resume(returning: cached)
                    return
                }
                let image = (try? serviceArtwork(address: address))
                    .flatMap { CoverDecoder.decode(Data($0), maxPixels: 384) }
                if let image {
                    images.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * 4))
                }
                continuation.resume(returning: image)
            }
        }
    }
}

struct StreamingCover: View {
    let link: ServiceLink
    let size: CGFloat
    @State private var image: UIImage?
    var body: some View {
        CoverArtwork(image: image).frame(width: size, height: size)
            .task(id: link.artworkUrl) {
                image = nil
                guard let address = link.artworkUrl else { return }
                let loaded = await StreamingArtworkCache.image(address)
                if !Task.isCancelled { image = loaded }
            }
    }
}

func streamingProviderName(_ provider: PublicProvider) -> String {
    provider == .youtube ? "YouTube Music" : "Spotify"
}

/// Home shelves and library pages use the same live service account. The Rust
/// session owns a short-lived per-account metadata cache; no private library
/// data is persisted by this view.
struct StreamingWorkspace: View {
    let provider: PublicProvider
    let session: ServiceAccount
    let page: String
    let query: String
    let onPlay: (ServiceLink, [ServiceLink]) -> Void
    let onManage: () -> Void
    let onBrowse: (String) -> Void
    @State private var parent: ServiceLink?
    @State private var search = ""
    @State private var revision = 0
    @State private var rows: [ServiceLink] = []
    @State private var shelves: [AccountShelf] = []
    @State private var next: String?
    @State private var busy = false
    @State private var failed = false
    @State private var generation = UUID()

    private var home: Bool { page == "Home" && parent == nil }
    private var kind: AccountBrowse {
        if let parent { return parent.kind == "album" ? .albumItems : .playlistItems }
        switch page {
        case "Playlists": return .playlists
        case "Albums": return .albums
        case "Search": return .search
        default: return .favorites
        }
    }
    private var taskKey: String {
        "\(revision):\(parent?.kind ?? ""):\(parent?.id ?? ""):\(search)"
    }

    private func open(_ link: ServiceLink, context: [ServiceLink]) {
        if link.kind == "playlist" || link.kind == "album" { parent = link }
        else { onPlay(link, context) }
    }

    var body: some View {
        Section {
            if let parent {
                Button { self.parent = nil } label: { Label(parent.title, systemImage: "chevron.left") }
                HStack(alignment: .center, spacing: 12) {
                    StreamingCover(link: parent, size: 100)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(parent.title).font(.title2.bold())
                        Text(parent.subtitle).font(.caption).foregroundStyle(.secondary)
                        Button("Play collection") {
                            if provider == .youtube {
                                if let first = rows.first(where: { $0.kind == "video" }) { onPlay(first, rows) }
                            } else { onPlay(parent, rows) }
                        }.buttonStyle(.borderedProminent)
                        .disabled(provider == .youtube && !rows.contains(where: { $0.kind == "video" }))
                    }
                }
            } else if page == "Search" {
                Button { search = query.trimmingCharacters(in: .whitespacesAndNewlines); revision += 1 } label: {
                    Label("Search \(streamingProviderName(provider))", systemImage: "magnifyingglass")
                }.disabled(busy || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if !search.isEmpty && search != query.trimmingCharacters(in: .whitespacesAndNewlines) {
                    Text("Results for \(search)").font(.caption).foregroundStyle(.secondary)
                }
            }
            if home {
                ForEach(Array(shelves.enumerated()), id: \.offset) { _, shelf in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(LocalizedStringKey(shelf.title)).font(.title3.bold())
                            Spacer()
                            if ["Playlists","Favorites","Albums"].contains(shelf.title) {
                                Button("See all") { onBrowse(shelf.title) }.buttonStyle(.plain)
                            }
                        }
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(Array(shelf.items.enumerated()), id: \.offset) { _, item in
                                    Button { open(item, context: shelf.items) } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            StreamingCover(link: item, size: 132)
                                            Text(item.title).font(.subheadline.weight(.medium)).lineLimit(2)
                                            Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }.frame(width: 132, alignment: .leading)
                                    }.buttonStyle(.plain)
                                }
                            }
                        }.scrollIndicators(.hidden)
                    }.padding(.vertical, 6)
                }
            } else {
                let visible = page == "Search" || query.isEmpty ? rows : rows.filter {
                    $0.title.localizedCaseInsensitiveContains(query) || $0.subtitle.localizedCaseInsensitiveContains(query)
                }
                ForEach(Array(visible.enumerated()), id: \.offset) { _, item in
                    Button { open(item, context: visible) } label: {
                        HStack(spacing: 12) {
                            StreamingCover(link: item, size: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).foregroundStyle(.primary).lineLimit(1)
                                Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: item.kind == "playlist" || item.kind == "album" ? "chevron.right" : "play.circle")
                                .foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain)
                }
                if next != nil {
                    Button("Load more") { Task { await loadMore() } }.disabled(busy)
                }
            }
            if busy { ProgressView() }
            if failed {
                Text("Some content could not be loaded. Refresh or reconnect the account.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !busy && !failed && (home ? shelves.isEmpty : rows.isEmpty) && (page != "Search" || !search.isEmpty) {
                Text("No items available.").foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(streamingProviderName(provider)).font(.headline)
                    Text(session.accountName()).font(.caption)
                }
                Spacer()
                Button("Account", action: onManage)
                Button {
                    session.refreshLibrary()
                    revision += 1
                } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh").disabled(busy)
            }
        }
        .task(id: taskKey) { await load() }
    }

    @MainActor private func load() async {
        let id = UUID()
        generation = id
        rows = []; shelves = []; next = nil; failed = false
        guard page != "Search" || !search.isEmpty || parent != nil else { busy = false; return }
        busy = true
        defer { if generation == id { busy = false } }
        let account = session
        if home {
            // Incrementally show saved shelves even if the live provider feed
            // is slow or the provider denies access to a particular section.
            for (title, type) in [("Playlists", AccountBrowse.playlists), ("Favorites", .favorites), ("Albums", .albums)] {
                do {
                    let result = try await Task.detached { try account.browse(kind: type, query: "", parent: "", cursor: nil) }.value
                    guard !Task.isCancelled, generation == id else { return }
                    if !result.items.isEmpty {
                        shelves.append(AccountShelf(title: title, items: Array(result.items.prefix(12))))
                    }
                } catch {
                    guard !Task.isCancelled, generation == id else { return }
                    failed = true
                }
            }
            do {
                let feed = try await Task.detached { try account.homeFeed() }.value
                guard !Task.isCancelled, generation == id else { return }
                shelves = feed + shelves
            } catch {
                if !Task.isCancelled && generation == id { failed = true }
            }
        } else {
            let type = kind, text = search, collection = parent?.id ?? ""
            do {
                let result = try await Task.detached { try account.browse(kind: type, query: text, parent: collection, cursor: nil) }.value
                guard !Task.isCancelled, generation == id else { return }
                rows = result.items; next = result.next
            } catch {
                if !Task.isCancelled && generation == id { failed = true }
            }
        }
    }

    @MainActor private func loadMore() async {
        guard !busy, let cursor = next else { return }
        let id = generation, account = session, type = kind, text = search, collection = parent?.id ?? ""
        busy = true
        defer { if generation == id { busy = false } }
        do {
            let result = try await Task.detached { try account.browse(kind: type, query: text, parent: collection, cursor: cursor) }.value
            guard !Task.isCancelled, generation == id else { return }
            var seen = Set(rows.map { $0.kind + ":" + $0.id })
            rows += result.items.filter { seen.insert($0.kind + ":" + $0.id).inserted }
            next = result.next
        } catch { if generation == id { failed = true } }
    }
}
