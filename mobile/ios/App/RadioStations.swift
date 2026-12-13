import SwiftUI

struct RadioStationsView: View {
    let directory: String
    let onPlay: (MobileRadioStation) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var stations: [MobileRadioStation] = []
    @State private var name = ""
    @State private var address = ""
    @State private var busy = true
    @State private var failed = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Station name", text: $name)
                    TextField("https://…", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Add station") {
                        let n = name, u = address
                        Task {
                            await refresh {
                                _ = try addMobileRadioStation(directory: directory, name: n, address: u)
                            }
                            if !failed { name = ""; address = "" }
                        }
                    }.disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty || address.isEmpty)
                } footer: {
                    Text("Use a public HTTPS audio stream without login details or URL parameters.")
                }
                if busy { ProgressView() }
                if failed { Text("Could not update radio stations. Check the name and stream address.").foregroundStyle(.red) }
                Section("Internet radio") {
                    ForEach(stations, id: \.id) { station in
                        Button { onPlay(station) } label: { Label(station.name, systemImage: "play.circle") }
                            .disabled(busy)
                            .swipeActions {
                                Button(role: .destructive) {
                                    Task { await refresh { try deleteMobileRadioStation(directory: directory, id: station.id) } }
                                } label: { Label("Delete", systemImage: "trash") }
                            }
                    }
                }
            }
            .navigationTitle("Internet radio")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .task { await refresh {} }
        }
    }

    @MainActor private func refresh(_ operation: @escaping @Sendable () throws -> Void) async {
        busy = true
        failed = false
        defer { busy = false }
        do {
            let path = directory
            stations = try await Task.detached(priority: .utility) {
                try operation()
                return try listMobileRadioStations(directory: path)
            }.value
        } catch { failed = true }
    }
}
