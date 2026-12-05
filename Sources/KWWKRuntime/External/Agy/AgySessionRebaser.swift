import Foundation
#if canImport(SQLite3)
import SQLite3
#endif

/// Errors thrown while rebasing Antigravity session metadata to a new `cwd`.
public enum AgySessionRebaseError: Error, LocalizedError, Sendable, Equatable {
    case databaseNotFound(String)
    case activeWALPresent(String)
    case sqliteUnavailable(String)
    case sqliteError(String)
    case invalidIdentifier(String)

    public var errorDescription: String? {
        switch self {
        case .databaseNotFound(let path):
            return "Antigravity session database not found: \(path)"
        case .activeWALPresent(let path):
            return "Refusing to rebase SQLite database with active WAL file: \(path)"
        case .sqliteUnavailable(let reason):
            return "SQLite support unavailable on this platform: \(reason)"
        case .sqliteError(let message):
            return "SQLite rebase error: \(message)"
        case .invalidIdentifier(let name):
            return "Invalid SQLite identifier: \(name)"
        }
    }
}

/// Summary of a session rebase operation.
public struct AgySessionRebaseResult: Sendable, Hashable {
    public var rowsUpdated: Int
    public var jsonFilesUpdated: Int

    public init(rowsUpdated: Int = 0, jsonFilesUpdated: Int = 0) {
        self.rowsUpdated = rowsUpdated
        self.jsonFilesUpdated = jsonFilesUpdated
    }
}

/// Safely updates Antigravity session metadata (`cwd` / workspace path) when a
/// workspace directory moves on disk.
///
/// Safety guarantees:
/// - Rejects databases with a non-empty `-wal` file by default so active
///   transactions from another process are never corrupted.
/// - Uses strictly parameterized SQL queries (`?` bindings) and allow-listed
///   identifier validation (never interpolating paths or session IDs into SQL).
/// - Uses native `SQLite3` where available (`canImport(SQLite3)`), and falls
///   back cleanly to parameterized `python3` `sqlite3` on Linux builds without
///   a system SQLite Swift module (such as static musl).
public struct AgySessionRebaser: Sendable {
    public var allowWithActiveWAL: Bool

    public init(allowWithActiveWAL: Bool = false) {
        self.allowWithActiveWAL = allowWithActiveWAL
    }

    /// Rebase `cwd` in an Antigravity SQLite session database.
    @discardableResult
    public func rebaseSQLiteDatabase(
        at databaseURL: URL,
        table: String = "sessions",
        cwdColumn: String = "cwd",
        idColumn: String = "id",
        sessionId: String? = nil,
        oldCwd: String? = nil,
        newCwd: String
    ) throws -> AgySessionRebaseResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: databaseURL.path) else {
            throw AgySessionRebaseError.databaseNotFound(databaseURL.path)
        }
        try verifyNoActiveWAL(at: databaseURL)
        try Self.validateSQLIdentifier(table)
        try Self.validateSQLIdentifier(cwdColumn)
        try Self.validateSQLIdentifier(idColumn)

        #if canImport(SQLite3)
        let updated = try rebaseUsingNativeSQLite(
            databasePath: databaseURL.path,
            table: table,
            cwdColumn: cwdColumn,
            idColumn: idColumn,
            sessionId: sessionId,
            oldCwd: oldCwd,
            newCwd: newCwd
        )
        return AgySessionRebaseResult(rowsUpdated: updated)
        #elseif os(Linux)
        let updated = try rebaseUsingPythonSQLite(
            databasePath: databaseURL.path,
            table: table,
            cwdColumn: cwdColumn,
            idColumn: idColumn,
            sessionId: sessionId,
            oldCwd: oldCwd,
            newCwd: newCwd
        )
        return AgySessionRebaseResult(rowsUpdated: updated)
        #else
        throw AgySessionRebaseError.sqliteUnavailable("Neither SQLite3 nor subprocess python3 is available")
        #endif
    }

    /// Rebase `cwd` fields inside JSON metadata files under `metadataDirectory`.
    @discardableResult
    public func rebaseJSONMetadata(
        in metadataDirectory: URL,
        oldCwd: String,
        newCwd: String
    ) throws -> AgySessionRebaseResult {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: metadataDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return AgySessionRebaseResult()
        }

        var updatedCount = 0
        for fileURL in entries where fileURL.pathExtension.lowercased() == "json" {
            guard let data = try? Data(contentsOf: fileURL),
                  var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                continue
            }
            var changed = false
            for key in ["cwd", "workspacePath", "workspace_path", "projectPath", "project_path"] {
                if let current = object[key] as? String, current == oldCwd {
                    object[key] = newCwd
                    changed = true
                }
            }
            if changed {
                let encoded = try JSONSerialization.data(
                    withJSONObject: object,
                    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                )
                try encoded.write(to: fileURL, options: .atomic)
                updatedCount += 1
            }
        }
        return AgySessionRebaseResult(jsonFilesUpdated: updatedCount)
    }

    private func verifyNoActiveWAL(at databaseURL: URL) throws {
        guard !allowWithActiveWAL else { return }
        let fm = FileManager.default
        for suffix in ["-wal", "-journal"] {
            let sidecarPath = databaseURL.path + suffix
            guard fm.fileExists(atPath: sidecarPath) else { continue }
            if let attrs = try? fm.attributesOfItem(atPath: sidecarPath),
               let size = attrs[.size] as? NSNumber,
               size.intValue > 0 {
                throw AgySessionRebaseError.activeWALPresent(sidecarPath)
            }
        }
    }

    private static func validateSQLIdentifier(_ name: String) throws {
        guard !name.isEmpty,
              name.unicodeScalars.allSatisfy({ scalar in
                  let v = scalar.value
                  return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || v == 95
              }),
              !(name.first?.isNumber ?? true) else {
            throw AgySessionRebaseError.invalidIdentifier(name)
        }
    }

    #if canImport(SQLite3)
    private func rebaseUsingNativeSQLite(
        databasePath: String,
        table: String,
        cwdColumn: String,
        idColumn: String,
        sessionId: String?,
        oldCwd: String?,
        newCwd: String
    ) throws -> Int {
        var db: OpaquePointer?
        let openResult = sqlite3_open_v2(databasePath, &db, SQLITE_OPEN_READWRITE, nil)
        defer { if let db { sqlite3_close(db) } }
        guard openResult == SQLITE_OK, let db else {
            let err = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed (\(openResult))"
            throw AgySessionRebaseError.sqliteError(err)
        }

        var clauses: [String] = []
        var bindings: [String] = [newCwd]
        if let sessionId {
            clauses.append("\"\(idColumn)\" = ?")
            bindings.append(sessionId)
        }
        if let oldCwd {
            clauses.append("\"\(cwdColumn)\" = ?")
            bindings.append(oldCwd)
        }
        let whereSQL = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        let sql = "UPDATE \"\(table)\" SET \"\(cwdColumn)\" = ?\(whereSQL)"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw AgySessionRebaseError.sqliteError(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, value) in bindings.enumerated() {
            let bindResult = value.withCString { cstr in
                sqlite3_bind_text(stmt, Int32(idx + 1), cstr, -1, transient)
            }
            guard bindResult == SQLITE_OK else {
                throw AgySessionRebaseError.sqliteError(String(cString: sqlite3_errmsg(db)))
            }
        }

        let stepResult = sqlite3_step(stmt)
        guard stepResult == SQLITE_DONE else {
            throw AgySessionRebaseError.sqliteError(String(cString: sqlite3_errmsg(db)))
        }
        return Int(sqlite3_changes(db))
    }
    #endif

    #if os(Linux)
    private func rebaseUsingPythonSQLite(
        databasePath: String,
        table: String,
        cwdColumn: String,
        idColumn: String,
        sessionId: String?,
        oldCwd: String?,
        newCwd: String
    ) throws -> Int {
        guard let python = StdioProcessSupervisor.findExecutable("python3") else {
            throw AgySessionRebaseError.sqliteUnavailable("python3 not found for Linux SQLite fallback")
        }
        let script = #"""
import json, sqlite3, sys
payload = json.loads(sys.argv[1])
db_path = payload["db_path"]
table = payload["table"]
cwd_col = payload["cwd_col"]
id_col = payload["id_col"]
new_cwd = payload["new_cwd"]
session_id = payload["session_id"]
old_cwd = payload["old_cwd"]
conn = sqlite3.connect(db_path)
try:
    clauses = []
    params = [new_cwd]
    if session_id is not None:
        clauses.append(f'"{id_col}" = ?')
        params.append(session_id)
    if old_cwd is not None:
        clauses.append(f'"{cwd_col}" = ?')
        params.append(old_cwd)
    where_sql = (" WHERE " + " AND ".join(clauses)) if clauses else ""
    cur = conn.execute(f'UPDATE "{table}" SET "{cwd_col}" = ?{where_sql}', params)
    conn.commit()
    print(json.dumps({"updated": cur.rowcount}))
finally:
    conn.close()
"""#
        struct PythonSQLitePayload: Encodable {
            let db_path: String
            let table: String
            let cwd_col: String
            let id_col: String
            let new_cwd: String
            let session_id: String?
            let old_cwd: String?
        }
        let payload = PythonSQLitePayload(
            db_path: databasePath,
            table: table,
            cwd_col: cwdColumn,
            id_col: idColumn,
            new_cwd: newCwd,
            session_id: sessionId,
            old_cwd: oldCwd
        )
        let payloadData = try JSONEncoder().encode(payload)
        let payloadString = String(decoding: payloadData, as: UTF8.self)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-c", script, payloadString]
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
        let stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            let msg = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw AgySessionRebaseError.sqliteError(msg.isEmpty ? "python3 sqlite3 exited \(process.terminationStatus)" : msg)
        }
        if let obj = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any],
           let updated = obj["updated"] as? Int {
            return updated
        }
        return 0
    }
    #endif
}
