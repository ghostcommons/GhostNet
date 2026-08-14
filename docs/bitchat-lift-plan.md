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

## License note

Unlicense is about as permissive as it gets — public domain, no attribution required, no copyleft. Worth keeping a comment pointing back to the source file for anything adapted closely, purely so a future contributor can diff against upstream bitchat if it fixes a bug in shared logic later. Not a legal requirement, just good hygiene.
