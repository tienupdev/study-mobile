import Foundation
import PostgresClientKit

/// "Sync with remote": pushes local changes to PostgreSQL, plus a one-time initial download.
///
/// Compatibility rules (local SQLite ↔ remote PostgreSQL):
///  - Ids are kept equal on both sides. Patients are matched by `synced_id` (id on the remote) and, for rows
///    never pushed, by the unique `patient_code`. A different patient already owning the id or the code on the
///    remote is a CONFLICT: the whole sync is rolled back and nothing is changed remotely.
///  - Values are cast explicitly (::date, ::timestamp, ::gender_enum, …) because SQLite stores them as text.
///  - Rows are inserted with explicit ids; the identity sequences are advanced afterwards so the web app's
///    next INSERT does not collide with ids created offline.
///  - The push is one transaction and idempotent, so a dropped connection can simply be retried.
enum RemoteSync {
    struct Report {
        var patients = 0
        var records = 0
        var deletes = 0

        var isEmpty: Bool { patients + records + deletes == 0 }
        var summary: String {
            var parts: [String] = []
            if patients > 0 { parts.append("\(patients) bệnh nhân") }
            if records > 0 { parts.append("\(records) hồ sơ") }
            if deletes > 0 { parts.append("\(deletes) lượt xóa") }
            return parts.isEmpty ? "Không có thay đổi." : parts.joined(separator: ", ")
        }
    }

    // MARK: - Single-flight guard

    private static let lock = NSLock()
    private static var running = false

    private static func begin() throws {
        lock.lock(); defer { lock.unlock() }
        if running { throw StudyDB.DBError(message: "Đang đồng bộ, vui lòng đợi.") }
        running = true
    }

    private static func end() {
        lock.lock(); running = false; lock.unlock()
    }

    // MARK: - Push

    static func push() async throws -> Report {
        try begin()
        defer { end() }
        let snap = try await StudyDB.shared.pendingSnapshot()
        if snap.isEmpty { return Report() }
        try await RemoteDB.shared.perform { c in try pushSnapshot(snap, on: c) }
        try await StudyDB.shared.markSynced(snap)
        return Report(patients: snap.patients.count, records: snap.records.count, deletes: snap.deletes.count)
    }

    private static func pushSnapshot(_ snap: SyncSnapshot, on c: Connection) throws {
        try RemoteDB.run(c, "BEGIN")
        do {
            // 1. deletions (records first, then patients)
            for d in snap.deletes where d.kind == "record" {
                try RemoteDB.run(c, "DELETE FROM patient_records WHERE id = $1", [d.remoteId])
            }
            for d in snap.deletes where d.kind == "patient" {
                try RemoteDB.run(c, "DELETE FROM patients WHERE id = $1", [d.remoteId])
            }
            // 2. patients (parents before records)
            // Swapped ids (A: 1→2 while B: 2→1) cannot be applied row by row: each UPDATE checks the primary key
            // immediately, so the first move collides with the row that still holds the target id.
            // Phase A parks every moved row on a temporary id; phase B (below) moves it to its final id.
            let current = try parkMovedPatients(snap.patients, on: c)
            for p in snap.patients { try upsert(p, from: current[p.id], on: c) }
            // 3. records (immutable: insert only)
            for r in snap.records { try insert(r, on: c) }
            // 4. keep identity sequences ahead of the explicit ids we inserted
            for table in ["patients", "patient_records"] {
                try RemoteDB.run(c, """
                    SELECT setval(pg_get_serial_sequence('\(table)', 'id'),
                                  GREATEST(COALESCE(MAX(id), 0), 1), COALESCE(MAX(id), 0) > 0) FROM \(table)
                    """)
            }
            try RemoteDB.run(c, "COMMIT")
        } catch {
            _ = try? RemoteDB.run(c, "ROLLBACK")
            throw error
        }
    }

    private static func pg(_ s: String?) -> PostgresValueConvertible? {
        if let s { return s }
        return nil
    }

    private static func conflict(_ message: String) -> StudyDB.DBError {
        StudyDB.DBError(message: "Xung đột dữ liệu: \(message)\nChưa có gì được gửi lên máy chủ.")
    }

    /// Phase A of a push: moves every patient whose id is changing to a temporary id that no row can hold
    /// (above every existing and target id). Returns, per local patient id, the remote id its row now has.
    private static func parkMovedPatients(_ patients: [SyncPatient], on c: Connection) throws -> [Int: Int] {
        var current: [Int: Int] = [:]
        let remoteMax = try RemoteDB.run(c, "SELECT COALESCE(MAX(id), 0)::bigint FROM patients")[0][0].int()
        let base = max(remoteMax, patients.map { max($0.id, $0.syncedId ?? 0) }.max() ?? 0) + 1
        for p in patients {
            guard let old = p.syncedId else { continue }   // never pushed: nothing to move
            if old == p.id {
                current[p.id] = old
                continue
            }
            let temp = base + old
            try RemoteDB.run(c, "UPDATE patients SET id = $1::bigint WHERE id = $2::bigint", [temp, old])
            current[p.id] = temp
        }
        return current
    }

    /// Phase B: moves the row (currently at `from`, if it is on the remote) to its final id and updates its fields.
    private static func upsert(_ p: SyncPatient, from current: Int?, on c: Connection) throws {
        let updateSQL = """
            UPDATE patients SET id = $1::bigint, patient_code = $2, full_name = $3, date_of_birth = $4::date,
              gender = $5::gender_enum, address = $6, phone = $7, updated_at = $8::timestamp
            WHERE id = $9::bigint RETURNING id
            """
        func update(from oldId: Int) throws -> Bool {
            let rows = try RemoteDB.run(c, updateSQL, [p.id, p.code, p.fullName, p.dateOfBirth, p.gender,
                                                       pg(p.address), pg(p.phone), p.updatedAt, oldId])
            return !rows.isEmpty
        }

        do {
            // Already on the remote: update it in place (its id was parked in phase A if it changed).
            if let current, try update(from: current) { return }

            // Never pushed (or deleted remotely): match by patient code.
            let byCode = try RemoteDB.run(c, "SELECT id FROM patients WHERE patient_code = $1", [p.code])
            if let existing = try byCode.first?[0].int() {
                guard existing == p.id else {
                    throw conflict("mã \(p.code) đã có trên máy chủ với ID \(existing) (trên máy là \(p.id)).")
                }
                _ = try update(from: p.id)
                return
            }
            let byId = try RemoteDB.run(c, "SELECT patient_code FROM patients WHERE id = $1", [p.id])
            if let other = try byId.first?[0].string() {
                throw conflict("ID \(p.id) đã được dùng cho bệnh nhân \(other) trên máy chủ.")
            }
            try RemoteDB.run(c, """
                INSERT INTO patients (id, patient_code, full_name, date_of_birth, gender, address, phone, created_at, updated_at)
                VALUES ($1::bigint, $2, $3, $4::date, $5::gender_enum, $6, $7, $8::timestamp, $9::timestamp)
                """, [p.id, p.code, p.fullName, p.dateOfBirth, p.gender, pg(p.address), pg(p.phone), p.createdAt, p.updatedAt])
        } catch let e as StudyDB.DBError {
            throw e
        } catch {
            throw StudyDB.DBError(message: "Không đồng bộ được bệnh nhân \(p.code) (ID \(p.id)): \(error)\nChưa có gì được gửi lên máy chủ.")
        }
    }

    private static func insert(_ r: SyncRecord, on c: Connection) throws {
        let inserted = try RemoteDB.run(c, """
            INSERT INTO patient_records (id, patient_id, category, time_point, data, note, created_at)
            VALUES ($1::bigint, $2::bigint, $3::photo_category_enum, $4::time_point_enum, $5, $6, $7::timestamp)
            ON CONFLICT (id) DO NOTHING RETURNING id
            """, [r.id, r.patientId, r.category, r.timePoint, r.data, pg(r.note), r.createdAt])
        if !inserted.isEmpty { return }

        // The id exists already: fine if it is the very same record (a retried sync), otherwise a conflict.
        let same = try RemoteDB.run(c, """
            SELECT 1 FROM patient_records
            WHERE id = $1::bigint AND patient_id = $2::bigint AND category = $3::photo_category_enum
              AND time_point = $4::time_point_enum AND data = $5
            """, [r.id, r.patientId, r.category, r.timePoint, r.data])
        if same.isEmpty {
            throw conflict("hồ sơ ID \(r.id) đã tồn tại trên máy chủ với nội dung khác.")
        }
    }

    // MARK: - One-time initial download

    /// Downloads every patient and record into the (empty) local database.
    static func pullInitial() async throws -> Report {
        try begin()
        defer { end() }
        let (patients, records) = try await RemoteDB.shared.perform { c -> ([SyncPatient], [SyncRecord]) in
            let ps = try RemoteDB.run(c, """
                SELECT id, patient_code, full_name, date_of_birth::text, gender::text, address, phone,
                       created_at::text, updated_at::text
                FROM patients ORDER BY id
                """).map { r in
                SyncPatient(id: try r[0].int(), syncedId: try r[0].int(), code: try r[1].string(), fullName: try r[2].string(),
                            dateOfBirth: String(try r[3].string().prefix(10)), gender: try r[4].string(),
                            address: try r[5].optionalString(), phone: try r[6].optionalString(),
                            createdAt: try r[7].string(), updatedAt: try r[8].string())
            }
            let rs = try RemoteDB.run(c, """
                SELECT id, patient_id, category::text, time_point::text, data, note, created_at::text
                FROM patient_records ORDER BY id
                """).map { r in
                SyncRecord(id: try r[0].int(), patientId: try r[1].int(), category: try r[2].string(),
                           timePoint: try r[3].string(), data: try r[4].string(),
                           note: try r[5].optionalString(), createdAt: try r[6].string())
            }
            return (ps, rs)
        }
        try await StudyDB.shared.applyInitialPull(patients: patients, records: records)
        return Report(patients: patients.count, records: records.count, deletes: 0)
    }
}
