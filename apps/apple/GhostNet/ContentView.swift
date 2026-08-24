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

/// Hardcoded stand-ins for physical Ghosts (Milestone 6) — there's no real
/// proximity detection yet, so a small fixed set lets join/leave/switch be
/// exercised through the app. Named after the design doc's own running
/// examples (docs/carry-ttl-scope-semantics.md's Concert/Train scenario).
private struct GhostOption: Identifiable {
    let id: String
    let label: String
}

private let availableGhosts: [GhostOption] = [
    GhostOption(id: "concert-ghost", label: "Concert"),
    GhostOption(id: "train-ghost", label: "Train"),
    GhostOption(id: "campus-ghost", label: "Campus"),
]

/// Vertical-slice screen, not a real feed UI yet — proves Swift can create
/// and list signed objects through the Rust core (Milestone 1), exchange
/// them with nearby peers over BLE (Milestone 2), require a bounded TTL on
/// everything created (Milestone 3), thread comments under their post
/// (Milestone 4), react/un-react to a post, comment, or nested reply
/// (Milestone 5), and now join/leave/switch between Ghosts (Milestone 6).
/// See CLAUDE.md for the current milestone's acceptance criteria.
struct ContentView: View {
    @State private var store: GhostNetStore?
    @State private var objects: [GhostNetFeedPost] = []
    @State private var draftText: String = ""
    @State private var selectedTTL: TTLPreset = .oneDay
    @State private var errorMessage: String?
    @State private var connectedPeerCount: Int = 0
    /// Which of `availableGhosts` is currently selected/displayed.
    @State private var currentGhostScope: String = availableGhosts[0].id
    /// Whether we're actually a member of `currentGhostScope` right now —
    /// distinct from which Ghost is merely *selected* in the picker.
    /// Drives whether the compose/feed UI shows at all, per the design
    /// doc's access rule: leaving (or never having joined) means no live
    /// feed, full stop, even though cached objects for it are untouched.
    @State private var isMemberOfCurrentGhost = false
    /// Per-parent reply drafts, keyed by whichever post or comment id the
    /// reply box belongs to — one text field per reply box, not one
    /// shared field, so replying to a comment doesn't clobber the post's
    /// draft (or another comment's).
    @State private var commentDrafts: [String: String] = [:]
    /// This device's own outstanding reaction id per (target id, reaction
    /// type) — target being a post OR a comment/nested reply, both react
    /// through the same `reactionRow(for:reactions:)`. What makes the
    /// reaction button a real toggle (tap to react, tap again to
    /// un-react) rather than only ever creating new reactions.
    /// `ghostnet-core`'s tallies are aggregate only (count per type, not
    /// per-author detail — see `GhostNetReactionTally`), so there's no way
    /// to derive "did *I* react" from `feed()` alone; this has to be
    /// tracked separately.
    /// Known limitation, not silently glossed over: this is in-memory
    /// only, so it doesn't survive an app relaunch. Post-relaunch, tapping
    /// react again creates a harmless-but-redundant second reaction object
    /// instead of resuming toggle state — the tally still only counts this
    /// device once either way, since `ghostnet-core`'s aggregation keys on
    /// (author, reaction_type) regardless of how many reaction objects
    /// that author has outstanding.
    @State private var myReactionIDs: [String: [String: String]] = [:]

    private let reactionTypes = ["👍", "❤️", "😂"]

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

                Picker("Ghost", selection: $currentGhostScope) {
                    ForEach(availableGhosts) { ghost in
                        Text(ghost.label).tag(ghost.id)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("ghostPicker")
                .onChange(of: currentGhostScope) { oldScope, newScope in
                    switchGhost(from: oldScope, to: newScope)
                }

                if isMemberOfCurrentGhost {
                    Button("Leave Ghost") { leaveCurrentGhost() }
                        .accessibilityIdentifier("leaveGhostButton")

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

                    List(objects) { feedPost in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(feedPost.post.payload)
                            Text(feedPost.post.createdAt, style: .relative)
                                .font(.caption2)
                                .foregroundStyle(.secondary)

                            reactionRow(for: feedPost.post.id, reactions: feedPost.reactions)

                            ForEach(feedPost.comments) { node in
                                HStack(alignment: .top, spacing: 4) {
                                    Spacer().frame(width: CGFloat(node.depth + 1) * 16)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(node.comment.payload)
                                            .font(.subheadline)
                                        Text(node.comment.createdAt, style: .relative)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        reactionRow(for: node.comment.id, reactions: node.reactions)
                                        replyBox(for: node.comment.id)
                                    }
                                }
                            }

                            replyBox(for: feedPost.post.id)
                        }
                    }
                    .accessibilityIdentifier("feedList")
                } else {
                    Text("You're not currently a member of this Ghost.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("notAMemberLabel")
                    Button("Join Ghost") { joinCurrentGhost() }
                        .accessibilityIdentifier("joinGhostButton")
                    Spacer()
                }
            }
            .padding()
            .navigationTitle("GhostNet (debug)")
        }
        .onAppear(perform: setUp)
    }

    private func setUp() {
        do {
            let store = try GhostNetStore.open(ghostScope: currentGhostScope, transport: GhostNetBLETransport())
            store.onObjectsChanged = { [weak store] in
                guard let store else { return }
                refreshFeed(using: store)
            }
            store.onPeerCountChanged = { count in
                connectedPeerCount = count
            }
            self.store = store
            // Auto-join the first Ghost on launch rather than starting
            // "in nothing." The concept doc's own framing is "open
            // GhostNet -> the runtime determines the current local
            // Ghost(s) -> you immediately see what's local" — real
            // physical detection is the actual product target, and the
            // manual join/leave/switch UI here exists to simulate the
            // movement a real device would eventually detect on its own,
            // not to model an opt-in gate as the end state. Every Ghost
            // transition after this first one is still fully manual.
            joinCurrentGhost()
        } catch {
            errorMessage = "Failed to open store: \(error)"
        }
    }

    private func joinCurrentGhost() {
        guard let store else { return }
        do {
            try store.joinGhost(currentGhostScope)
            isMemberOfCurrentGhost = true
            refreshFeed(using: store)
        } catch {
            isMemberOfCurrentGhost = false
            errorMessage = "Failed to join Ghost: \(error)"
        }
    }

    private func leaveCurrentGhost() {
        guard let store else { return }
        do {
            try store.leaveGhost(currentGhostScope)
            isMemberOfCurrentGhost = false
            // The feed itself is inaccessible now (NotMember) — clear the
            // stale render rather than leave last-fetched objects on
            // screen. Nothing underlying was deleted; leave_ghost only
            // ever touches ghost_memberships, never objects.
            objects = []
        } catch {
            errorMessage = "Failed to leave Ghost: \(error)"
        }
    }

    /// Switching is leave-then-join composed here, not a core primitive
    /// (docs/carry-ttl-scope-semantics.md / ghostnet-core's
    /// `leave_ghost` doc comment). Leaving the old scope is best-effort
    /// (`try?`) — if we weren't actually a member of it, there's nothing
    /// to leave, and that's fine.
    private func switchGhost(from oldScope: String, to newScope: String) {
        guard let store else { return }
        if isMemberOfCurrentGhost {
            try? store.leaveGhost(oldScope)
        }
        store.currentGhostScope = newScope
        do {
            try store.joinGhost(newScope)
            isMemberOfCurrentGhost = true
            refreshFeed(using: store)
        } catch {
            isMemberOfCurrentGhost = false
            objects = []
            errorMessage = "Failed to join Ghost: \(error)"
        }
    }

    private func createPost() {
        guard let store else { return }
        do {
            _ = try store.createTextPost(ghostScope: currentGhostScope, text: draftText, ttlSeconds: selectedTTL.seconds)
            draftText = ""
            refreshFeed(using: store)
        } catch {
            errorMessage = "Failed to create post: \(error)"
        }
    }

    /// One row of reaction buttons for a target — a post or a comment/
    /// nested reply, reused wherever it's placed the same way
    /// `replyBox(for:)` is. Tapping a type you haven't reacted with yet
    /// reacts; tapping the same type again un-reacts, by retracting this
    /// device's own previously-created reaction for that type (tracked in
    /// `myReactionIDs`).
    @ViewBuilder
    private func reactionRow(for targetID: String, reactions: [GhostNetReactionTally]) -> some View {
        HStack(spacing: 8) {
            ForEach(reactionTypes, id: \.self) { type in
                let isMine = myReactionIDs[targetID]?[type] != nil
                Button("\(type) \(tallyCount(in: reactions, type: type))") {
                    toggleReaction(type, on: targetID)
                }
                .buttonStyle(.bordered)
                .tint(isMine ? .accentColor : .secondary)
                .accessibilityIdentifier("reactionButton_\(type)")
            }
        }
    }

    private func tallyCount(in reactions: [GhostNetReactionTally], type: String) -> Int {
        reactions.first(where: { $0.reactionType == type })?.count ?? 0
    }

    private func toggleReaction(_ type: String, on targetID: String) {
        guard let store else { return }
        do {
            if let existingReactionID = myReactionIDs[targetID]?[type] {
                _ = try store.createRetraction(ghostScope: currentGhostScope, reactionID: existingReactionID)
                myReactionIDs[targetID]?[type] = nil
            } else {
                let record = try store.createReaction(
                    ghostScope: currentGhostScope, reactionType: type, ttlSeconds: selectedTTL.seconds, parentID: targetID)
                myReactionIDs[targetID, default: [:]][type] = record.id
            }
            refreshFeed(using: store)
        } catch {
            errorMessage = "Failed to react: \(error)"
        }
    }

    /// Reply box for one parent — a post (depth-0 replies) or a comment
    /// (depth-1+ replies). Same box, same wiring pattern, reused wherever
    /// it's placed, so the visual style stays identical regardless of
    /// which parent it's attached to.
    @ViewBuilder
    private func replyBox(for parentID: String) -> some View {
        HStack {
            TextField("Reply…", text: commentDraftBinding(for: parentID))
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("commentTextField")
            Button("Reply") { createComment(on: parentID) }
                .disabled((commentDrafts[parentID] ?? "").isEmpty)
                .accessibilityIdentifier("commentButton")
        }
        .padding(.top, 2)
    }

    private func commentDraftBinding(for parentID: String) -> Binding<String> {
        Binding(
            get: { commentDrafts[parentID, default: ""] },
            set: { commentDrafts[parentID] = $0 }
        )
    }

    private func createComment(on parentID: String) {
        guard let store else { return }
        let text = commentDrafts[parentID, default: ""]
        guard !text.isEmpty else { return }
        do {
            _ = try store.createComment(ghostScope: currentGhostScope, text: text, ttlSeconds: selectedTTL.seconds, parentID: parentID)
            commentDrafts[parentID] = ""
            refreshFeed(using: store)
        } catch {
            errorMessage = "Failed to create comment: \(error)"
        }
    }

    private func refreshFeed(using store: GhostNetStore) {
        do {
            objects = try store.feed(ghostScope: currentGhostScope)
        } catch {
            errorMessage = "Failed to load feed: \(error)"
        }
    }
}

#Preview {
    ContentView()
}
