import SwiftUI

struct PlayingQueueView: View {
    @ObservedObject var library: Library
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if library.shuffling {
                    Text("Shuffled playback order. Turn shuffle off to reorder manually.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if library.queue.isEmpty {
                    ContentUnavailableView("Queue is empty", systemImage: "music.note.list")
                }
                ForEach(Array(library.queue.enumerated()), id: \.offset) { row in
                    let (index, track) = row
                    let active = track.id == library.current?.id
                    VStack(alignment: .leading, spacing: 6) {
                        Button { library.selectQueueEntry(track.id) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                if active { Text("Now playing").font(.caption).foregroundStyle(Color.accentColor) }
                                Text(track.title).lineLimit(1).foregroundStyle(.primary)
                                Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain)
                        if !active {
                            HStack {
                                Spacer()
                                Button { library.moveQueueEntry(track.id, by: -1) } label: {
                                    Image(systemName: "arrow.up")
                                }.disabled(library.shuffling || index <= (library.index ?? -1) + 1)
                                    .accessibilityLabel("Move up")
                                Button { library.moveQueueEntry(track.id, by: 1) } label: {
                                    Image(systemName: "arrow.down")
                                }.disabled(library.shuffling || index <= (library.index ?? -1) || index >= library.queue.count - 1)
                                    .accessibilityLabel("Move down")
                                Button(role: .destructive) { library.removeQueueEntry(track.id) } label: {
                                    Image(systemName: "minus.circle")
                                }.accessibilityLabel("Remove from queue")
                            }.buttonStyle(.borderless)
                        }
                    }
                }
            }
            .navigationTitle("Playing queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear upcoming") { library.clearUpcoming() }
                        .disabled(library.index.map { $0 >= library.queue.count - 1 } ?? true)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
