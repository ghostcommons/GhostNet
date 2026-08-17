# First task to hand Claude Code on your Mac

**Historical.** This was Milestone 1's opening prompt, kept here as a record of the original framing, not as a current task list — Milestone 1 (2026-08-14) and Milestone 2 (2026-08-17) are both done and verified on real hardware. See `README.md` for current status.

Paste this as the opening prompt in this repo:

---

Read `CLAUDE.md`, `docs/GhostNet_Concept.md`, `docs/GhostNet_Implementation.md`, and `docs/bitchat-lift-plan.md` before doing anything else.

This repo has a written-but-never-compiled Rust core (`crates/ghostnet-core`) and a written-but-never-compiled SwiftUI shell (`apps/ios`). It was scaffolded in a sandbox with no Rust toolchain and no Xcode, so nothing in it has actually been built or run. Your first job is to make it real, not to add features.

Milestone 1 acceptance criteria (already stated in CLAUDE.md — restate them back before starting so we agree):

1. `cargo build && cargo test` succeeds in `crates/ghostnet-core`. Fix whatever dependency-version issues come up (see the README's note on `ed25519-dalek`/`rand_core`).
2. Generate real UniFFI Swift bindings and confirm they compile.
3. Create the Xcode project per `apps/ios/README.md`, wire in the generated bindings, and replace the placeholder logic in `GhostNetCoreBridge.swift` with real calls into `GhostNetCore`.
4. Get the app running in the iOS Simulator: create a text post, see it appear in the list, force-quit and relaunch, confirm identity and posts persisted.
5. Do not touch BLE/transport yet. `MockTransport` stays a placeholder for this milestone.

Do not build the feed UI, ranking, media, or anything from later phases. Do not add a backend. If you hit a design question not answered in the docs, stop and ask rather than guessing — especially anything that would touch the architectural invariants in CLAUDE.md.

---

Milestone 2, once that's solid, is the BLE transport work described in `docs/bitchat-lift-plan.md` — adapting the specific bitchat files listed there into `apps/ios/Transport/`, behind the `GhostNetTransport` protocol already defined in this repo. That's real device testing, not simulator — Bluetooth doesn't work in the iOS Simulator.
