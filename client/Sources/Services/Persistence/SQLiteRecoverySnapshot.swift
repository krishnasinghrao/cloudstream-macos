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
        var sourceStoreIdentifier: String? = nil
    }
    struct Failure: LocalizedError {
        let detail: String
        /// SQLite's extended result code when SQLite reported the failure.
        var code: Int32? = nil
        var errorDescription: String? { "Couldn't create a verified recovery copy: \(detail)" }
    }

    /// Run before ModelContainer opens an older store, so recovery for an
    /// older compatible binary also preserves its original schema metadata.
    static func needsSchemaRecovery(_ source: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: source.path) else { return false }
        return try withReadOnlyDatabase(source, openFailure: "The existing store cannot be inspected before migration.") { (database: OpaquePointer) -> Bool in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, "SELECT 1 FROM sqlite_master WHERE type='table' AND upper(name)='ZLIBRARYMIGRATIONRECORD'", -1, &statement, nil) == SQLITE_OK else {
                throw inspectionFailure("The existing schema could not be inspected", database)
            }
            defer { sqlite3_finalize(statement) }
            let result = sqlite3_step(statement)
            guard result == SQLITE_ROW || result == SQLITE_DONE else { throw inspectionFailure("The existing schema could not be read", database) }
            return result == SQLITE_DONE
        }
    }

    /// Recover the pre-schema artifact after a process died before the marker
    /// commit. Basenames alone cannot identify a store recreated at the same path.
    static func originalSchemaSnapshot(source: URL, directory: URL) throws -> URL? {
        guard FileManager.default.fileExists(atPath: directory.path),
              let owner = try storeIdentifier(source) else { return nil }
        var candidates: [(URL, Date)] = []
        for generation in try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            guard UUID(uuidString: generation.lastPathComponent) != nil else { continue }
            let values = try generation.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            let snapshot = generation.appendingPathComponent("recovery.store")
            // SIGKILL during creation can leave an unpublished partial image.
            // Only the atomic manifest publication admits a candidate.
            guard FileManager.default.fileExists(atPath: snapshot.path),
                  FileManager.default.fileExists(atPath: generation.appendingPathComponent("manifest.json").path) else { continue }
            let manifest: Manifest
            do { manifest = try readManifest(snapshot) }
            catch {
                // Recovery directories are shared by profile stores. A bad
                // artifact from another UUID cannot disable this profile.
                if (try? storeIdentifier(snapshot)) == owner { throw error }
                continue
            }
            guard manifest.reason == "before-provider-identity-schema-v2",
                  manifest.sourceStore == source.lastPathComponent else { continue }
            if let identifier = manifest.sourceStoreIdentifier {
                guard identifier == owner else { continue }
            } else {
                // Earlier version-1 manifests did not record this field.
                guard try storeIdentifier(snapshot) == owner else { continue }
            }
            candidates.append((snapshot, manifest.createdAt))
        }
        guard let latest = candidates.max(by: { $0.1 < $1.1 })?.0 else { return nil }
        try verify(latest)
        guard try storeIdentifier(latest) == owner else { throw Failure(detail: "The original recovery copy belongs to another store.") }
        guard try needsSchemaRecovery(latest) else {
            throw Failure(detail: "The original recovery copy does not contain the original schema.")
        }
        return latest
    }

    private static func storeIdentifier(_ source: URL) throws -> String? {
        try withReadOnlyDatabase(source, openFailure: "The recovery store identity cannot be inspected.") { (database: OpaquePointer) -> String? in
            var statement: OpaquePointer?
            // Non-CoreData SQLite fixture stores need no schema lineage recovery.
            guard sqlite3_prepare_v2(database, "SELECT Z_UUID FROM Z_METADATA", -1, &statement, nil) == SQLITE_OK else {
                if sqlite3_errcode(database) == SQLITE_ERROR { return nil }
                throw inspectionFailure("The store identity cannot be read", database)
            }
            defer { sqlite3_finalize(statement) }
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return nil }
            guard result == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else {
                throw inspectionFailure("The store identity could not be read", database)
            }
            let identifier = String(cString: value)
            guard sqlite3_step(statement) == SQLITE_DONE, UUID(uuidString: identifier) != nil else {
                throw Failure(detail: "The store identity is ambiguous or invalid.")
            }
            return identifier
        }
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
            snapshotSHA256: try SHA256.hexDigest(ofFileAt: destination), reason: reason, sourceStoreIdentifier: try storeIdentifier(destination))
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
    /// starts with `reasonPrefix`. Other copies (the schema and identity
    /// migration ones) are never touched; a folder that can't be read is left.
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
        try withReadOnlyDatabase(snapshot, openFailure: "The recovery database cannot be opened.") { (database: OpaquePointer) -> Void in
            try integrityCheck(database)
        }
    }

    private static func copyDatabase(source: URL, destination: URL) throws {
        try withReadOnlyDatabase(source, openFailure: "The database cannot be opened.") { (input: OpaquePointer) -> Void in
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
                if isWALSetupFailure(result) {
                    throw Failure(detail: walSetupDetail("The database could not be copied", code: result), code: result)
                }
                throw Failure(detail: "The database is busy or its snapshot could not be written. Retry when current work finishes.", code: result)
            }
            try integrityCheck(output)
        }
    }

    /// True for the result codes SQLite gives when a read-only connection
    /// can't set up the -wal or -shm file of a WAL-mode store.
    private static func isWALSetupFailure(_ code: Int32) -> Bool {
        let primary = code & 0xff
        return primary == SQLITE_CANTOPEN || primary == SQLITE_READONLY
    }

    private static func walSetupDetail(_ what: String, code: Int32) -> String {
        "\(what) (SQLite \(code & 0xff)): its write-ahead log files can't be opened. Check that the folder holding the library can be written to."
    }

    private static func inspectionFailure(_ what: String, _ database: OpaquePointer) -> Failure {
        let code = sqlite3_extended_errcode(database)
        if isWALSetupFailure(code) { return Failure(detail: walSetupDetail(what, code: code), code: code) }
        return Failure(detail: "\(what) (SQLite \(code & 0xff)). Retry after current database work finishes.", code: code)
    }

    /// Runs `body` on a read-only connection to the store at `url`.
    ///
    /// A WAL-mode store that was closed cleanly has no -wal or -shm file, and
    /// a read-only connection that can't create them refuses the store with
    /// SQLITE_CANTOPEN or SQLITE_READONLY (#68). With no WAL frames on disk
    /// and no rollback journal, every committed page is in the main file, so
    /// the store is then read as immutable. That read counts only if no WAL
    /// frames appeared and the main file didn't change while it ran: in WAL
    /// mode a writer changes the main file only by checkpointing frames.
    private static func withReadOnlyDatabase<T>(_ url: URL, openFailure: String,
                                                _ body: (OpaquePointer) throws -> T) throws -> T {
        do {
            return try withConnection(url.path, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
                                      openFailure: openFailure, body)
        } catch let failure as Failure {
            guard let code = failure.code, isWALSetupFailure(code), canReadAsImmutable(url) else { throw failure }
            let before = fileState(url)
            let result = try withConnection(immutableURI(url),
                                            flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI,
                                            openFailure: openFailure, body)
            guard canReadAsImmutable(url), before != nil, fileState(url) == before else {
                throw Failure(detail: "The store changed while it was being inspected. Retry after current database work finishes.")
            }
            return result
        }
    }

    private static func withConnection<T>(_ filename: String, flags: Int32, openFailure: String,
                                          _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(filename, &handle, flags, nil)
        guard opened == SQLITE_OK, let database = handle else {
            let code = handle.map { sqlite3_extended_errcode($0) } ?? opened
            if let handle { sqlite3_close(handle) }
            throw Failure(detail: openFailure, code: code)
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 1000)
        return try body(database)
    }

    /// A WAL-format main file with no WAL frames and no rollback journal on
    /// disk holds every committed page by itself.
    private static func canReadAsImmutable(_ url: URL) -> Bool {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: url.path + "-journal") else { return false }
        if fileManager.fileExists(atPath: url.path + "-wal") {
            guard let size = (try? fileManager.attributesOfItem(atPath: url.path + "-wal"))?[.size] as? NSNumber,
                  size.int64Value == 0 else { return false }
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 20), header.count == 20 else { return false }
        // Header bytes 18 and 19 are the write and read format versions; 2 is WAL.
        return header[header.startIndex + 18] == 2 && header[header.startIndex + 19] == 2
    }

    private struct FileState: Equatable {
        let size: Int64
        let modified: Date
    }

    private static func fileState(_ url: URL) -> FileState? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return FileState(size: size.int64Value, modified: modified)
    }

    private static func immutableURI(_ url: URL) -> String {
        // A file URL percent-encodes spaces, "?" and "#", which SQLite decodes.
        URL(fileURLWithPath: url.path).absoluteString + "?mode=ro&immutable=1"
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
