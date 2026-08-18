import SwiftUI

/// A small set of TTL presets for the compose flow — every GhostNet object
/// must expire (docs/carry-ttl-scope-semantics.md), so there's no "forever"
/// option here, just a bounded choice of how long. All comfortably under
/// ghostnet-core's 7-day ceiling for posts.
private enum TTLPreset: CaseIterable, Identifiable {
    case oneHour, oneDay, sevenDays

    var id: Self { self }

    var seconds: Int64 {
        switch self {
        case .oneHour: return 60 * 60
        case .oneDay: return 24 * 60 * 60
        case .sevenDays: return 7 * 24 * 60 * 60
        }
    }

    var label: String {
        switch self {
        case .oneHour: return "1 hour"
        case .oneDay: return "24 hours"
        case .sevenDays: return "7 days"
        }
    }
}

/// Vertical-slice screen, not a real feed UI yet — proves Swift can create
/// and list signed objects through the Rust core (Milestone 1), exchange
/// them with nearby peers over BLE (Milestone 2), and now require a bounded
/// TTL on everything created (Milestone 3). See CLAUDE.md for the current
/// milestone's acceptance criteria.
struct ContentView: View {
    @State private var store: GhostNetStore?
    @State private var objects: [GhostNetObject] = []
    @State private var draftText: String = ""
    @State private var selectedTTL: TTLPreset = .oneDay
    @State private var errorMessage: String?
    @State private var connectedPeerCount: Int = 0

    private let ghostScope = "local-debug-ghost"

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 12) {
                if let store {
                    Text("Identity: \(store.identityPublicKeyHex())")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text("Nearby peers: \(connectedPeerCount)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("peerCountLabel")
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                HStack {
                    TextField("Post something to this Ghost…", text: $draftText)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("postTextField")
                    Button("Post") { createPost() }
                        .disabled(draftText.isEmpty)
                        .accessibilityIdentifier("postButton")
                }

                Picker("Expires after", selection: $selectedTTL) {
                    ForEach(TTLPreset.allCases) { preset in
                        Text(preset.label).tag(preset)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("ttlPicker")

                List(objects) { object in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(object.payload)
                        Text(object.createdAt, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("feedList")
            }
            .padding()
            .navigationTitle("GhostNet (debug)")
        }
        .onAppear(perform: setUp)
    }

    private func setUp() {
        do {
            let store = try GhostNetStore.open(ghostScope: ghostScope, transport: GhostNetBLETransport())
            store.onObjectsChanged = { [weak store] in
                guard let store else { return }
                refreshFeed(using: store)
            }
            store.onPeerCountChanged = { count in
                connectedPeerCount = count
            }
            self.store = store
            refreshFeed(using: store)
        } catch {
            errorMessage = "Failed to open store: \(error)"
        }
    }

    private func createPost() {
        guard let store else { return }
        do {
            _ = try store.createTextPost(ghostScope: ghostScope, text: draftText, ttlSeconds: selectedTTL.seconds)
            draftText = ""
            refreshFeed(using: store)
        } catch {
            errorMessage = "Failed to create post: \(error)"
        }
    }

    private func refreshFeed(using store: GhostNetStore) {
        do {
            objects = try store.feed(ghostScope: ghostScope)
        } catch {
            errorMessage = "Failed to load feed: \(error)"
        }
    }
}

#Preview {
    ContentView()
}
