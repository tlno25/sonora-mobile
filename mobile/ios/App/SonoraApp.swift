import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import Combine

@main
struct SonoraApp: App {
    var body: some Scene { WindowGroup { LibraryView() } }
}

@MainActor
final class Playback: ObservableObject {
    @Published private(set) var title: String?
    @Published private(set) var playing = false
    @Published var failure: String?
    private var player: AVAudioPlayer?
    private var scopedSource: URL?

    deinit { scopedSource?.stopAccessingSecurityScopedResource() }

    func open(_ source: URL) {
        let access = source.startAccessingSecurityScopedResource()
        var adopted = false
        defer { if access && !adopted { source.stopAccessingSecurityScopedResource() } }
        do {
            let next = try AVAudioPlayer(contentsOf: source)
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            player?.stop()
            scopedSource?.stopAccessingSecurityScopedResource()
            scopedSource = access ? source : nil
            adopted = true
            player = next
            title = source.deletingPathExtension().lastPathComponent
            playing = next.play()
        } catch { failure = error.localizedDescription }
    }

    func toggle() {
        guard let player else { return }
        if player.isPlaying { player.pause() } else { _ = player.play() }
        playing = player.isPlaying
    }

    func update() { playing = player?.isPlaying ?? false }
}

struct LibraryView: View {
    @StateObject private var playback = Playback()
    @State private var importing = false
    @State private var status = "Opening library…"
    private let tick = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            List {
                Section { Text(status).font(.footnote).foregroundStyle(.secondary) }
                Section {
                    Button("Open audio file", systemImage: "folder") { importing = true }
                    if let title = playback.title {
                        HStack {
                            Label(title, systemImage: "music.note").lineLimit(1)
                            Spacer()
                            Button { playback.toggle() } label: { Image(systemName: playback.playing ? "pause.fill" : "play.fill") }
                                .accessibilityLabel(playback.playing ? "Pause" : "Play")
                        }
                    }
                }
                if let failure = playback.failure { Text(failure).foregroundStyle(.red) }
            }
            .navigationTitle("Library")
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
                switch result {
                case .success(let source): playback.open(source)
                case .failure(let error): playback.failure = error.localizedDescription
                }
            }
            .onReceive(tick) { _ in playback.update() }
            .task {
                status = await Task.detached {
                    do {
                        let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("Sonora", isDirectory: true)
                        let count = try initializeLibrary(directory: folder.path)
                        return count == 1 ? "Core \(mobileCoreVersion()) · Library ready" : "Library schema unavailable"
                    } catch { return "Library unavailable: \(error.localizedDescription)" }
                }.value
            }
        }
    }
}
