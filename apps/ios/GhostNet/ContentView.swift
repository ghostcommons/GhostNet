import SwiftUI

/// Phase 1-2 vertical-slice screen. Deliberately not a feed UI yet — it
/// proves that Swift can create and list signed objects through the Rust
/// core (Milestone 1) and now exchange them with nearby peers over BLE
/// (Milestone 2). See CLAUDE.md for the current milestone's acceptance
/// criteria.
struct ContentView: View {
    @State private var store: GhostNetStore?
    @State private var objects: [GhostNetObject] = []
    @State private var draftText: String = ""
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
            _ = try store.createTextPost(ghostScope: ghostScope, text: draftText, ttlSeconds: nil)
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
