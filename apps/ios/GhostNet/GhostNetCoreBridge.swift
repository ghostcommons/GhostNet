import Foundation

// Thin wrapper around the UniFFI-generated bindings for `ghostnet-core`
// (`apps/ios/Generated/ghostnet_core.swift`).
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
    private let core: GhostNetCore

    static func open() throws -> GhostNetStore {
        let dbURL = try FileManager.default
            .url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("ghostnet.sqlite")

        do {
            let core = try GhostNetCore(dbPath: dbURL.path)
            return GhostNetStore(core: core)
        } catch {
            throw GhostNetStoreError.underlying(String(describing: error))
        }
    }

    private init(core: GhostNetCore) {
        self.core = core
    }

    func identityPublicKeyHex() -> String {
        core.identity().publicKeyHex
    }

    func createTextPost(ghostScope: String, text: String, ttlSeconds: Int64?) throws -> GhostNetObject {
        do {
            let record = try core.createObject(
                objectType: "post", ghostScope: ghostScope, payload: text, ttlSeconds: ttlSeconds)
            return GhostNetObject(record: record)
        } catch {
            throw GhostNetStoreError.underlying(String(describing: error))
        }
    }

    func feed(ghostScope: String) throws -> [GhostNetObject] {
        do {
            return try core.feed(ghostScope: ghostScope).map(GhostNetObject.init(record:))
        } catch {
            throw GhostNetStoreError.underlying(String(describing: error))
        }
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

    init(record: SignedObjectRecord) {
        id = record.id
        objectType = record.objectType
        authorPublicKeyHex = record.authorPublicKeyHex
        createdAt = Date(timeIntervalSince1970: TimeInterval(record.createdAt))
        expiresAt = record.expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        ghostScope = record.ghostScope
        payload = record.payload
    }
}
