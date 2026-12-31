import CryptoKit
import Foundation
import SQLite3

/// SQLite's backup API includes committed WAL contents in one consistent image.
/// Copying the live .store file alone would not provide this recovery contract.
enum SQLiteRecoverySnapshot {
    struct Manifest: Codable, Sendable {
        let version: Int
        let createdAt: Date
        let sourceStore: String
        let snapshotSHA256: String
        let reason: String
    }
    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { "Couldn't create a verified recovery copy: \(detail)" }
    }

    private static func readManifest(_ snapshot: URL) throws -> Manifest {
        let handle = try FileHandle(forReadingFrom: snapshot.deletingLastPathComponent().appendingPathComponent("manifest.json"))
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 64 * 1024 + 1) ?? Data()
        guard data.count <= 64 * 1024 else { throw Failure(detail: "The recovery manifest is oversized.") }
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard manifest.version == 1, manifest.createdAt.timeIntervalSince1970.isFinite else {
            throw Failure(detail: "The recovery manifest is unsupported or invalid.")
        }
        return manifest
    }

    static func create(source: URL, directory: URL, reason: String) throws -> URL {
        let generation = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: generation, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let destination = generation.appendingPathComponent("recovery.store")
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: generation) } }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil,
            attributes: [.posixPermissions: 0o600]) else { throw Failure(detail: "The recovery destination is unavailable.") }
        try copyDatabase(source: source, destination: destination)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.synchronize()
        let manifest = Manifest(version: 1, createdAt: Date(), sourceStore: source.lastPathComponent,
            snapshotSHA256: try SHA256.hexDigest(ofFileAt: destination), reason: reason)
        let manifestURL = generation.appendingPathComponent("manifest.json")
        try JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)
        let manifestHandle = try FileHandle(forWritingTo: manifestURL)
        defer { try? manifestHandle.close() }
        try manifestHandle.synchronize()
        try verify(destination)
        published = true
        return destination
    }

    /// Removes all but the newest `keep` copies of `sourceStore` whose reason
    /// starts with `reasonPrefix`; a folder that can't be read is left.
    static func prune(directory: URL, sourceStore: String, reasonPrefix: String, keep: Int) {
        guard let generations = try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return }
        var matching: [(URL, Date)] = []
        for generation in generations where UUID(uuidString: generation.lastPathComponent) != nil {
            guard let values = try? generation.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let manifest = try? readManifest(generation.appendingPathComponent("recovery.store")),
                  manifest.reason.hasPrefix(reasonPrefix), manifest.sourceStore == sourceStore else { continue }
            matching.append((generation, manifest.createdAt))
        }
        guard matching.count > keep else { return }
        for (generation, _) in matching.sorted(by: { $0.1 > $1.1 }).dropFirst(max(0, keep)) {
            try? FileManager.default.removeItem(at: generation)
        }
    }

    static func verify(_ snapshot: URL) throws {
        let manifest = try readManifest(snapshot)
        guard manifest.version == 1, try SHA256.hexDigest(ofFileAt: snapshot) == manifest.snapshotSHA256 else {
            throw Failure(detail: "Recovery copy verification failed.")
        }
        // Nothing writes to a finished copy, and it has no write-ahead log
        // that a read-only connection could open (#68). A file URL encodes
        // spaces, "?" and "#", which SQLite decodes.
        try withReadOnlyDatabase(URL(fileURLWithPath: snapshot.path).absoluteString + "?mode=ro&immutable=1", flags: SQLITE_OPEN_URI) {
            try integrityCheck($0)
        }
    }

    private static func copyDatabase(source: URL, destination: URL) throws {
        try withReadOnlyDatabase(source.path) { input in
            var output: OpaquePointer?
            defer { if let output { sqlite3_close(output) } }
            guard sqlite3_open_v2(destination.path, &output, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
                throw Failure(detail: "The recovery destination cannot be opened.")
            }
            sqlite3_busy_timeout(output, 1000)
            guard let backup = sqlite3_backup_init(output, "main", input, "main") else {
                throw Failure(detail: "SQLite could not initialize a consistent snapshot.")
            }
            var result: Int32 = SQLITE_ERROR
            for _ in 0..<20 {
                result = sqlite3_backup_step(backup, -1)
                if result == SQLITE_BUSY || result == SQLITE_LOCKED {
                    sqlite3_sleep(50)
                    continue
                }
                break
            }
            let finished = sqlite3_backup_finish(backup)
            guard result == SQLITE_DONE, finished == SQLITE_OK else {
                throw Failure(detail: "The database is busy or its snapshot could not be written (SQLite \(result & 0xff)). Retry when current work finishes.")
            }
            try integrityCheck(output)
        }
    }

    private static func withReadOnlyDatabase(_ filename: String, flags: Int32 = 0, _ body: (OpaquePointer) throws -> Void) throws {
        var handle: OpaquePointer?
        defer { if let handle { sqlite3_close(handle) } }
        let opened = sqlite3_open_v2(filename, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | flags, nil)
        guard opened == SQLITE_OK, let database = handle else {
            throw Failure(detail: "The database cannot be opened (SQLite \(opened)).")
        }
        sqlite3_busy_timeout(database, 1000)
        try body(database)
    }

    private static func integrityCheck(_ database: OpaquePointer?) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA integrity_check", -1, &statement, nil) == SQLITE_OK else {
            throw Failure(detail: "The database integrity check could not run.")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let result = sqlite3_column_text(statement, 0),
              String(cString: result) == "ok", sqlite3_step(statement) == SQLITE_DONE else {
            throw Failure(detail: "The recovery database did not pass its integrity check.")
        }
    }
}
