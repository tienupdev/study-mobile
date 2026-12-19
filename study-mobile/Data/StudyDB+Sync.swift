import Foundation

/// Local bookkeeping for "Sync with remote".
///
/// Model: push-only. Each patient remembers the id it has on the remote (`synced_id`) and a `dirty` flag;
/// each record has a `synced` flag; deletions of rows the remote knows about are queued in `sync_deletes`
/// by triggers. A sync takes a snapshot of all of that, replays it on Postgres in ONE transaction, then
/// clears the flags.

struct SyncPatient {
    var id: Int
    var syncedId: Int?
    var code: String
    var fullName: String
    var dateOfBirth: String
    var gender: String
    var address: String?
    var phone: String?
    var createdAt: String
    var updatedAt: String
}

struct SyncRecord {
    var id: Int
    var patientId: Int
    var category: String
    var timePoint: String
    var data: String
    var note: String?
    var createdAt: String
}

struct SyncDelete {
    var rowId: Int
    var kind: String   // "patient" | "record"
    var remoteId: Int
}

struct SyncSnapshot {
    var patients: [SyncPatient] = []
    var records: [SyncRecord] = []
    var deletes: [SyncDelete] = []
    var count: Int { patients.count + records.count + deletes.count }
    var isEmpty: Bool { count == 0 }
}

extension StudyDB {
    func pendingCount() async throws -> Int {
        try await perform { db in
            try db.query("""
                SELECT (SELECT COUNT(*) FROM patients WHERE dirty = 1)
                     + (SELECT COUNT(*) FROM patient_records WHERE synced = 0)
                     + (SELECT COUNT(*) FROM sync_deletes)
                """)[0].int(0)
        }
    }

    func pendingSnapshot() async throws -> SyncSnapshot {
        try await perform { db in
            var snap = SyncSnapshot()
            // Patients whose id changed (already on the remote) go first so a freed id can be reused.
            snap.patients = try db.query("""
                SELECT id, synced_id, patient_code, full_name, date_of_birth, gender, address, phone, created_at, updated_at
                FROM patients WHERE dirty = 1 ORDER BY (synced_id IS NULL), id
                """).map { r in
                SyncPatient(id: try r.int(0), syncedId: r.optionalInt(1), code: try r.string(2), fullName: try r.string(3),
                            dateOfBirth: try r.string(4), gender: try r.string(5), address: r.optionalString(6),
                            phone: r.optionalString(7), createdAt: try r.string(8), updatedAt: try r.string(9))
            }
            snap.records = try db.query("""
                SELECT id, patient_id, category, time_point, data, note, created_at
                FROM patient_records WHERE synced = 0 ORDER BY id
                """).map { r in
                SyncRecord(id: try r.int(0), patientId: try r.int(1), category: try r.string(2), timePoint: try r.string(3),
                           data: try r.string(4), note: r.optionalString(5), createdAt: try r.string(6))
            }
            snap.deletes = try db.query("SELECT id, kind, remote_id FROM sync_deletes ORDER BY id").map { r in
                SyncDelete(rowId: try r.int(0), kind: try r.string(1), remoteId: try r.int(2))
            }
            return snap
        }
    }

    /// Call after the remote transaction committed. Set-based: a handful of statements, not one per row.
    func markSynced(_ snap: SyncSnapshot) async throws {
        try await perform { db in
            try db.transaction {
                // Stay dirty if the row was edited again after the snapshot was taken.
                for chunk in snap.patients.chunked(400) {
                    let values = Array(repeating: "(?, ?)", count: chunk.count).joined(separator: ", ")
                    _ = try db.query("""
                        WITH v(id, u) AS (VALUES \(values))
                        UPDATE patients SET synced_id = id, dirty = CASE WHEN updated_at = (SELECT u FROM v WHERE v.id = patients.id) THEN 0 ELSE 1 END
                        WHERE id IN (SELECT id FROM v)
                        """, chunk.flatMap { [$0.id, $0.updatedAt] as [Any?] })
                }
                for chunk in snap.records.chunked(500) {
                    _ = try db.query("UPDATE patient_records SET synced = 1 WHERE id IN (\(chunk.map { String($0.id) }.joined(separator: ",")))")
                }
                for chunk in snap.deletes.chunked(500) {
                    _ = try db.query("DELETE FROM sync_deletes WHERE id IN (\(chunk.map { String($0.rowId) }.joined(separator: ",")))")
                }
            }
        }
    }

    // MARK: - One-time initial download

    /// nil = never decided; "done" / "skipped" afterwards.
    func initialPullState() async throws -> String? {
        try await perform { db in
            try db.query("SELECT value FROM meta WHERE key = 'initial_pull'").first?.optionalString(0)
        }
    }

    func setInitialPullState(_ value: String) async throws {
        try await perform { db in
            _ = try db.query("INSERT OR REPLACE INTO meta (key, value) VALUES ('initial_pull', ?)", [value])
        }
    }

    func localPatientCount() async throws -> Int {
        try await perform { db in try db.query("SELECT COUNT(*) FROM patients")[0].int(0) }
    }

    /// Fills an EMPTY local database with rows downloaded from the remote, marked as already synced.
    func applyInitialPull(patients: [SyncPatient], records: [SyncRecord]) async throws {
        try await perform { db in
            try db.transaction {
                guard try db.query("SELECT COUNT(*) FROM patients")[0].int(0) == 0 else {
                    throw DBError(message: "Cơ sở dữ liệu trên máy đã có dữ liệu, không thể tải đè")
                }
                for chunk in patients.chunked(80) {
                    let values = Array(repeating: "(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)", count: chunk.count).joined(separator: ", ")
                    _ = try db.query("""
                        INSERT INTO patients (id, patient_code, full_name, date_of_birth, gender, address, phone,
                                              created_at, updated_at, synced_id, dirty)
                        VALUES \(values)
                        """, chunk.flatMap { p in
                            [p.id, p.code, p.fullName, p.dateOfBirth, p.gender, p.address, p.phone,
                             p.createdAt, p.updatedAt, p.id] as [Any?] })
                }
                for chunk in records.chunked(100) {
                    let values = Array(repeating: "(?, ?, ?, ?, ?, ?, ?, 1)", count: chunk.count).joined(separator: ", ")
                    _ = try db.query("""
                        INSERT INTO patient_records (id, patient_id, category, time_point, data, note, created_at, synced)
                        VALUES \(values)
                        """, chunk.flatMap { r in
                            [r.id, r.patientId, r.category, r.timePoint, r.data, r.note, r.createdAt] as [Any?] })
                }
                _ = try db.query("INSERT OR REPLACE INTO meta (key, value) VALUES ('initial_pull', 'done')")
            }
        }
    }
}

extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
