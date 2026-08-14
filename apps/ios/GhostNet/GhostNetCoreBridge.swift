import Foundation

// Thin wrapper around the UniFFI-generated bindings for `ghostnet-core`.
//
// NOT YET COMPILED AGAINST REAL BINDINGS. `ghostnet-core` hasn't been built
// in this repo yet (see crates/ghostnet-core/README.md), so the generated
// `GhostNetCore` / `SignedObjectRecord` / `Identity` / `GhostNetError` Swift
// types referenced below don't exist as real UniFFI output yet — this file
// is written against the API surface `src/lib.rs` exports so that once
// `apps/ios/Generated/ghostnet_core.swift` exists, this should need only
// minor adjustment, not a rewrite.
//
// Keep app code talking to `GhostNetStore`, not the generated bindings
// directly — if UniFFI's generated names/shapes shift slightly across
// versions, only this file should need to change.

enum GhostNetStoreError: Error {
    case underlying(String)
}

/// App-facing wrapper over the Rust core. One instance per app launch,
/// backed by a SQLite file in the app's Documents directory.
final class GhostNetStore {
    // Once real bindings exist this holds a `GhostNetCore` (the UniFFI
    // object). Left as `Any` here purely so this file compiles standalone
    // before that type exists — replace with the real type when wiring in
    // the generated bindings.
    private let core: Any

    static func open() throws -> GhostNetStore {
        let dbURL = try FileManager.default
            .url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("ghostnet.sqlite")

        // Real implementation once bindings exist:
        //   let core = try GhostNetCore(dbPath: dbURL.path)
        //   return GhostNetStore(core: core)
        //
        // Placeholder until then so the rest of the app has something to
        // build/run against:
        return GhostNetStore(core: dbURL.path)
    }

    private init(core: Any) {
        self.core = core
    }

    func identityPublicKeyHex() -> String {
        // Real: core.identity().publicKeyHex
        "‹pending real UniFFI bindings›"
    }

    func createTextPost(ghostScope: String, text: String, ttlSeconds: Int64?) throws -> GhostNetObject {
        // Real:
        //   let record = try core.createObject(
        //       objectType: "post", ghostScope: ghostScope, payload: text, ttlSeconds: ttlSeconds)
        //   return GhostNetObject(record: record)
        throw GhostNetStoreError.underlying("ghostnet-core bindings not wired in yet")
    }

    func feed(ghostScope: String) throws -> [GhostNetObject] {
        // Real:
        //   return try core.feed(ghostScope: ghostScope).map(GhostNetObject.init(record:))
        []
    }
}

/// App-facing view of a `SignedObjectRecord`, decoupled from the generated
/// UniFFI type so SwiftUI views don't import generated code directly.
struct GhostNetObject: Identifiable {
    let id: String
    let objectType: String
    let authorPublicKeyHex: String
    let createdAt: Date
    let expiresAt: Date?
    let ghostScope: String
    let payload: String

    // Real: init(record: SignedObjectRecord) { ... map fields, createdAt =
    // Date(timeIntervalSince1970: TimeInterval(record.createdAt)) ... }
}
