import SwiftUI

struct QueueSidebar: View {
    @ObservedObject var library: Library
    var onClose: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var confirmClear = false
    @Environment(\.sonoraArtworkColors) private var colors
    private var palette: SonoraPalette { SonoraPalette(dark: colorScheme == .dark, adaptive: colors) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Queue").font(.headline)
                Spacer()
                Button("Clear") { confirmClear = true }.disabled(library.queue.isEmpty)
                    .font(.caption)
                Button(action: onClose) { SonoraIcon(name: "panel-right-open") }.accessibilityLabel("Close queue")
            }.padding(12)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(library.queue.enumerated()), id: \.offset) { row in
                        let (offset, track) = row
                        if offset == library.index {
                            Text("Now playing").font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                                .padding(.top, 8).padding(.horizontal, 8)
                        }
                        if let index = library.index, offset == index + 1 {
                            Text("Up next").font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                                .padding(.top, 8).padding(.horizontal, 8)
                        }
                        Button { library.selectQueueEntry(track.id) } label: {
                            HStack(spacing: 8) {
                                if track.remote {
                                    CoverArtwork(image: track.id == library.current?.id ? library.artwork : nil).frame(width: 38,height: 38)
                                } else {
                                    LocalCover(directory: library.artworkDirectory, trackID: track.id, size: 38)
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(track.title).font(.subheadline).lineLimit(1)
                                    Text(track.artist).font(.caption).foregroundStyle(palette.muted).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }.padding(8).background(track.id == library.current?.id ? palette.selected : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
                        }.buttonStyle(.plain)
                        .contextMenu {
                            if track.id != library.current?.id {
                                Button("Remove", role: .destructive) { library.removeQueueEntry(track.id) }
                            }
                        }
                    }
                }.padding(8)
            }
        }.frame(width: 245).background(palette.sidebar)
            .confirmationDialog("Stop playback and clear queue?", isPresented: $confirmClear) {
                Button("Clear", role: .destructive) { library.stopAndClearQueue() }
                Button("Cancel", role: .cancel) {}
            }
    }
}
