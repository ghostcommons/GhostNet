# What to lift from bitchat, and what not to

Source: https://github.com/permissionlesstech/bitchat (Unlicense / public domain — free to copy, modify, and ship without attribution). Inspected at commit reachable via `main` as of 2026-08-14, ~1,063 commits deep.

This is not a hackathon prototype. `bitchat/Services/BLE/` alone is ~50 files and ~11,000 lines, decomposed into small single-purpose types with real unit test coverage (`bitchatTests/Services/BLE*Tests.swift`, one test file per policy file). It already handles fragmentation over BLE's tiny MTU, connection scheduling and duty-cycling, multi-hop relay/fanout, Noise Protocol encrypted sessions, peer registries, *and* file transfer (`BLEFileTransferHandler.swift`, `MeshFileTransferring` protocol) — so the earlier assumption that bitchat is text-only was wrong; it has already solved a meaningful chunk of the media-over-mesh problem too.

Given the size, don't vendor the whole thing wholesale. `BLEService.swift` is 7,187 lines and is bitchat's own orchestrator — it wires up nicknames, favorites, Nostr fallback, Cashu token handling, group chat, bulletin boards, and voice streaming, none of which GhostNet wants. GhostNet needs its own (much smaller) orchestrator that wires the *generic* pieces below into the GhostNet object model instead.

## Reuse close to as-is (generic BLE-mesh problems, decoupled from bitchat's chat model)

- `BLEFragmentAssemblyBuffer.swift`, `BLEFragmentHandler.swift`, `BLEOutboundFragmentPlanner.swift`, `BLEOutboundFragmentTransferScheduler.swift` — splitting/reassembling payloads across BLE's MTU. This is pure plumbing, not chat-specific.
- `BLEConnectionScheduler.swift`, `BLEScanDutyPolicy.swift`, `BLEMaintenancePolicy.swift` — connection lifecycle and battery-aware duty cycling. Directly addresses concept doc §17 ("battery cost of continuous discovery/sync/caching").
- `BLEPeerRegistry.swift`, `BLEPeerRegistryStore.swift` — tracking known peers, connection state, last-seen. GhostNet needs the same shape of thing for its own peer model.
- `BLEFanoutSelector.swift`, `BLERouteForwardingPolicy.swift`, `BLERedundantLinkPolicy.swift`, `BLESourceRouteOriginationPolicy.swift` — multi-hop relay/flooding control. This is the piece that lets a Ghost extend beyond direct radio range, which matters a lot for GhostNet's crowd scenarios.
- `NoiseEncryptionService.swift` + the `BLENoise*` files — Noise Protocol session management. GhostNet's own invariant is "never invent cryptography"; reusing this instead of writing a new encrypted-session layer is the correct call, not a shortcut.
- `BLEFileTransferHandler.swift`, `BLEFileTransferPolicy.swift`, `BLEIncomingFileStore.swift`, `TransferProgressManager.swift` — bulk payload transfer over the mesh. Worth studying closely before building GhostNet's own image/video pipeline; it may cover more of concept doc §5 than expected.
- `localPackages/BitFoundation/` (a separate Swift package: `BinaryProtocol.swift`, `BinaryEncodingUtils.swift`, `CompressionUtil.swift`, `Data+SHA256.swift`, `MessagePadding.swift`) — low-level binary encoding utilities, mostly chat-format-agnostic.
- The `Transport` protocol shape (`bitchat/Services/Transport.swift`) as a *design pattern*, not literal code — it cleanly separates "what any transport must expose" (peer snapshots, connect/send/receive events, delegate callbacks) from BLE specifics. GhostNet should define its own `GhostNetTransport` protocol shaped like this, so a future Wi-Fi Aware or LAN adapter drops in the same way a future `NostrTransport` does for bitchat.

## Study, then rewrite for GhostNet's own model

- `BLEService.swift` itself — read it to understand how the pieces above get wired together, but don't port it. Write a GhostNet-sized orchestrator instead.
- `MessageRouter.swift`, `UnifiedPeerService.swift` — bitchat's message routing/peer-unification logic is built around `BitchatMessage`, nicknames, and favorites. The concepts (route to best available transport, unify peer identity across sessions) are relevant; the code is not directly reusable.
- `AnnounceV2Packet.swift`, `PeerCapabilities.swift`, `PeerID.swift` — bitchat's announce/capability format. GhostNet needs an equivalent (a peer needs to advertise protocol version + Ghost/scope hints per the implementation doc §9), but the payload shape should carry GhostNet's own fields, not bitchat's.

## Ignore entirely

`NostrTransport.swift`, `CashuTokenDecoder.swift`, `GroupProtocol.swift`/`GroupStore.swift`, `Board*.swift`, `GeohashPresenceService.swift`, `LocationNotes*.swift`, voice streaming (`MeshVoiceStreaming`), favorites, Cashu — all bitchat product features GhostNet doesn't have and shouldn't inherit as dead weight.

## Practical next step

This extraction is real engineering work — reading ~15-20 files closely, stripping bitchat-specific types out of the reusable ones, and getting it compiling against GhostNet's own `GhostNetTransport` protocol. It needs Xcode to do properly (compile-check as you go), which this scaffolding session didn't have. Recommended framing for that session:

> Study `bitchat/Services/BLE/` (cloned at [github.com/permissionlesstech/bitchat](https://github.com/permissionlesstech/bitchat)), focused on the files listed under "reuse close to as-is" in `docs/bitchat-lift-plan.md`. Adapt them into `apps/ios/GhostNet/Transport/`, replacing `BitchatMessage`/`PeerID`/bitchat-specific types with GhostNet's own, behind a new `GhostNetTransport` protocol modeled on bitchat's `Transport.swift`. Do not port `BLEService.swift`'s orchestration logic directly — write a smaller GhostNet-specific equivalent that only handles what Phase 1-2 needs (discover peers, exchange raw object bytes, hand them to `ghostnet-core` for validation). Compile and run on a real device before considering this done.

## Addendum (2026-08-17): what actually happened on the Milestone 2 pass

Re-cloned bitchat at the start of Milestone 2 and read the specific files this doc called "reuse close to as-is." The repo has grown a lot since the original pass (`BLEService.swift` is still 7,187 lines, but the `Services/BLE/` directory itself now has ~50 files, many new since this doc was written — `BLEIngressPacketGuard`, `BLELinkAuthState`, `BLEDirectedRelaySpool`, `BLERadioController`, etc.). Findings, file by file:

- **`BLEFragmentAssemblyBuffer.swift` / `BLEFragmentHandler.swift` / `BLEOutboundFragmentPlanner.swift`** — not the generic byte-splitters this doc assumed. They operate on `BitchatPacket` (bitchat's own binary wire format: type/senderID/recipientID/timestamp/payload/signature/ttl/**version**/**route**/isRSR), decode via `BinaryProtocol`, and the fragment header/planner logic is entangled with multi-hop source routing (`fragmentVersion` changes shape when `packet.route` is set) and gossip/resync bookkeeping for relay (`stalledBroadcastFragmentIDs`, `RequestSyncPacket`). Porting them "as-is" would mean also porting `BitchatPacket`, `BinaryProtocol`, `MessageType`, `RequestSyncPacket`, and `FileTransferLimits` — a materially bigger dependency graph than advertised, most of it (relay/resync) explicitly out of Milestone 2's single-hop scope anyway. **Decision: wrote GhostNet's own small fragmenter** (fixed header: fragment ID + index + total; reassembly buffer keyed by fragment ID) — same reassembly *shape* as bitchat's, but no code lifted.
- **`BLEPeerRegistry.swift` / `BLEPeerRegistryStore.swift`** — same story: `PeerID`, nicknames, `PeerCapabilities`, TOFU signing-key pinning across announces, bridge-geohash rendezvous. GhostNet needs a peer→{isConnected, lastSeen} map, which is maybe 10% of what's in `BLEPeerInfo`. **Decision: wrote a small GhostNet-native peer registry**, not a port. The `BLEPeerRegistryStore` lock-wrapper *pattern* (NSLock, `read`/`mutate` closures over a value-type registry) is worth keeping as a design note even though the concrete class isn't reusable.
- **`BLEConnectionScheduler.swift`** — genuinely reusable. Generic over `Peripheral`, touches only RSSI/Date/String peripheral IDs and `TransportConfig` constants for defaults. Adapted close to as-is (see `apps/ios/Transport/GhostNetConnectionScheduler.swift`), with GhostNet's own default constants substituted for `TransportConfig`.
- **`BLEScanDutyPolicy.swift`** — also genuinely reusable, zero peer-type coupling, pure duty-cycle math. Adapted close to as-is (`apps/ios/Transport/GhostNetScanDutyPolicy.swift`).
- **`BLEMaintenancePolicy.swift`** — mixed: the periodic-announce timing math is reusable, but it's bundled with directed-relay-spool flushing (out of scope). Not lifted; GhostNet's orchestrator does its own much simpler periodic-announce timer.
- **`Transport.swift`** — confirmed as "design pattern only," per the original plan. The real protocol is 300+ lines covering nicknames, Noise session plumbing, delivery receipts, groups, boards, voice — none of which apply. `apps/ios/Transport/GhostNetTransport.swift`'s existing minimal shape (peer snapshots, connect/send/receive events, delegate callbacks) was already right; no changes needed there.

Net effect: of the files this doc named "reuse close to as-is," 2 of ~9 were actually reused as-is (with attribution comments per CLAUDE.md). The rest were replaced with GhostNet-native equivalents, informed by reading bitchat's approach rather than by porting its code. This is worth knowing before assuming any *other* file in that list (e.g. `NoiseEncryptionService.swift` / `BLEFileTransferHandler.swift`, both deferred past Milestone 2) will be a clean lift when their turn comes — check again rather than assuming this doc's original assessment still holds.

## License note

Unlicense is about as permissive as it gets — public domain, no attribution required, no copyleft. Worth keeping a comment pointing back to the source file for anything adapted closely, purely so a future contributor can diff against upstream bitchat if it fixes a bug in shared logic later. Not a legal requirement, just good hygiene.
