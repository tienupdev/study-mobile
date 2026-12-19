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
            // 1. deletions (records first, then patients): one DELETE per kind (per chunk)
            for kind in ["record", "patient"] {
                let table = kind == "record" ? "patient_records" : "patients"
                for chunk in snap.deletes.filter({ $0.kind == kind }).chunked(1000) {
                    try RemoteDB.run(c, "DELETE FROM \(table) WHERE id IN (\(chunk.map { String($0.remoteId) }.joined(separator: ",")))")
                }
            }
            // 2. patients (parents before records)
            // Swapped ids (A: 1→2 while B: 2→1) cannot be applied row by row: each UPDATE checks the primary key
            // immediately, so the first move collides with the row that still holds the target id.
            // Phase A parks every moved row on a temporary id; phase B (below) moves it to its final id.
            let current = try parkMovedPatients(snap.patients, on: c)
            try upsertPatients(snap.patients, current: current, on: c)
            // 3. records (immutable: insert only)
            for chunk in snap.records.chunked(500) { try insertRecords(chunk, on: c) }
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

    /// Builds `($1::t1,$2::t2,…),(…)` for a multi-row VALUES list, plus the flattened parameters.
    private static func values(_ rows: [[PostgresValueConvertible?]], casts: [String]) -> (sql: String, params: [PostgresValueConvertible?]) {
        var params: [PostgresValueConvertible?] = []
        let tuples = rows.map { row in
            "(" + row.enumerated().map { i, v in
                params.append(v)
                return "$\(params.count)::\(casts[i])"
            }.joined(separator: ",") + ")"
        }
        return (tuples.joined(separator: ","), params)
    }

    /// Phase A of a push: moves every patient whose id is changing to a temporary id that no row can hold
    /// (above every existing and target id), in ONE UPDATE. Returns, per local patient id, the remote id its row now has.
    private static func parkMovedPatients(_ patients: [SyncPatient], on c: Connection) throws -> [Int: Int] {
        var current: [Int: Int] = [:]
        let remoteMax = try RemoteDB.run(c, "SELECT COALESCE(MAX(id), 0)::bigint FROM patients")[0][0].int()
        let base = max(remoteMax, patients.map { max($0.id, $0.syncedId ?? 0) }.max() ?? 0) + 1
        var moves: [(old: Int, temp: Int)] = []
        for p in patients {
            guard let old = p.syncedId else { continue }   // never pushed: nothing to move
            if old == p.id {
                current[p.id] = old
            } else {
                moves.append((old, base + old))
                current[p.id] = base + old
            }
        }
        for chunk in moves.chunked(1000) {
            let list = chunk.map { "(\($0.old)::bigint,\($0.temp)::bigint)" }.joined(separator: ",")
            try RemoteDB.run(c, "UPDATE patients p SET id = v.t FROM (VALUES \(list)) AS v(o, t) WHERE p.id = v.o")
        }
        return current
    }

    private static func patientRow(_ p: SyncPatient) -> [PostgresValueConvertible?] {
        [p.id, p.code, p.fullName, p.dateOfBirth, p.gender, pg(p.address), pg(p.phone)]
    }
    private static let patientCasts = ["bigint", "text", "text", "date", "gender_enum", "text", "text"]

    /// Phase B: moves each row (currently at its parked/own id) to its final id and updates its fields. Set-based:
    ///  1. one UPDATE for every row already known on the remote,
    ///  2. one SELECT to classify the rest (match by code / conflict / new),
    ///  3. one UPDATE for rows matched by code and one INSERT for new rows.
    private static func upsertPatients(_ patients: [SyncPatient], current: [Int: Int], on c: Connection) throws {
        // Returns the final ids that were actually updated.
        func update(_ items: [(p: SyncPatient, from: Int)]) throws -> Set<Int> {
            guard !items.isEmpty else { return [] }
            let v = values(items.map { [$0.from] + patientRow($0.p) + [$0.p.updatedAt] },
                           casts: ["bigint"] + patientCasts + ["timestamp"])
            let rows = try RemoteDB.run(c, """
                UPDATE patients t SET id = v.id, patient_code = v.code, full_name = v.name, date_of_birth = v.dob,
                  gender = v.gender, address = v.addr, phone = v.phone, updated_at = v.upd
                FROM (VALUES \(v.sql)) AS v(cur, id, code, name, dob, gender, addr, phone, upd)
                WHERE t.id = v.cur RETURNING t.id
                """, v.params)
            return Set(try rows.map { try $0[0].int() })
        }

        func wrap<T>(_ chunk: [SyncPatient], _ body: () throws -> T) throws -> T {
            do { return try body() }
            catch let e as StudyDB.DBError { throw e }
            catch {
                let who = chunk.count == 1 ? "bệnh nhân \(chunk[0].code) (ID \(chunk[0].id))" : "\(chunk.count) bệnh nhân"
                throw StudyDB.DBError(message: "Không đồng bộ được \(who): \(error)\nChưa có gì được gửi lên máy chủ.")
            }
        }

        var rest: [SyncPatient] = patients.filter { current[$0.id] == nil }   // never pushed: match by code
        let known = patients.filter { current[$0.id] != nil }
        for chunk in known.chunked(300) {
            try wrap(chunk) {
                let done = try update(chunk.map { ($0, current[$0.id]!) })
                // Not found any more (deleted on the remote): treat like a new row.
                rest += chunk.filter { !done.contains($0.id) }
            }
        }

        for chunk in rest.chunked(300) {
            try wrap(chunk) {
                let codes = chunk.map { $0.code }
                let marks = codes.indices.map { "$\($0 + 1)" }.joined(separator: ",")
                let ids = chunk.map { String($0.id) }.joined(separator: ",")
                let found = try RemoteDB.run(c, "SELECT id, patient_code FROM patients WHERE patient_code IN (\(marks)) OR id IN (\(ids))",
                                             codes)
                var byCode: [String: Int] = [:], byId: [Int: String] = [:]
                for r in found {
                    let id = try r[0].int(), code = try r[1].string()
                    byCode[code] = id; byId[id] = code
                }
                var toUpdate: [(p: SyncPatient, from: Int)] = [], toInsert: [SyncPatient] = []
                for p in chunk {
                    if let existing = byCode[p.code] {
                        guard existing == p.id else {
                            throw conflict("mã \(p.code) đã có trên máy chủ với ID \(existing) (trên máy là \(p.id)).")
                        }
                        toUpdate.append((p, p.id))
                    } else if let other = byId[p.id] {
                        throw conflict("ID \(p.id) đã được dùng cho bệnh nhân \(other) trên máy chủ.")
                    } else {
                        toInsert.append(p)
                    }
                }
                _ = try update(toUpdate)
                if !toInsert.isEmpty {
                    let v = values(toInsert.map { patientRow($0) + [$0.createdAt, $0.updatedAt] },
                                   casts: patientCasts + ["timestamp", "timestamp"])
                    try RemoteDB.run(c, """
                        INSERT INTO patients (id, patient_code, full_name, date_of_birth, gender, address, phone, created_at, updated_at)
                        VALUES \(v.sql)
                        """, v.params)
                }
            }
        }
    }

    /// Inserts a chunk of records in one statement. Ids that already exist are fine if they are the very same
    /// record (a retried sync), otherwise a conflict.
    private static func insertRecords(_ records: [SyncRecord], on c: Connection) throws {
        let v = values(records.map { [$0.id, $0.patientId, $0.category, $0.timePoint, $0.data, pg($0.note), $0.createdAt] },
                       casts: ["bigint", "bigint", "photo_category_enum", "time_point_enum", "text", "text", "timestamp"])
        let inserted = Set(try RemoteDB.run(c, """
            INSERT INTO patient_records (id, patient_id, category, time_point, data, note, created_at)
            VALUES \(v.sql)
            ON CONFLICT (id) DO NOTHING RETURNING id
            """, v.params).map { try $0[0].int() })
        let skipped = records.filter { !inserted.contains($0.id) }
        guard !skipped.isEmpty else { return }

        let existing = try RemoteDB.run(c, """
            SELECT id, patient_id, category::text, time_point::text, data FROM patient_records
            WHERE id IN (\(skipped.map { String($0.id) }.joined(separator: ",")))
            """)
        var byId: [Int: (Int, String, String, String)] = [:]
        for r in existing { byId[try r[0].int()] = (try r[1].int(), try r[2].string(), try r[3].string(), try r[4].string()) }
        for r in skipped {
            guard let e = byId[r.id], e == (r.patientId, r.category, r.timePoint, r.data) else {
                throw conflict("hồ sơ ID \(r.id) đã tồn tại trên máy chủ với nội dung khác.")
            }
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
