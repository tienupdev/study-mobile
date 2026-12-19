import Foundation

/// Offline-first store (SQLite on the device). Every screen reads and writes here;
/// `RemoteSync` pushes the changes to the remote PostgreSQL on demand.
/// All work runs on one serial queue.
final class StudyDB {
    static let shared = StudyDB()
    private let queue = DispatchQueue(label: "study.db")
    private var db: LocalDB?

    struct DBError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// SQL for "now", same text format as the Postgres TIMESTAMP cast to text.
    static let nowSQL = "strftime('%Y-%m-%d %H:%M:%f', 'now')"

    // MARK: - Connection

    func perform<T>(_ work: @escaping (LocalDB) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    cont.resume(returning: try work(try self.open()))
                } catch {
                    cont.resume(throwing: StudyDB.friendly(error))
                }
            }
        }
    }

    private func open() throws -> LocalDB {
        if let db { return db }
        let fm = FileManager.default
        let dir = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("StudyData", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let opened = try LocalDB(path: dir.appendingPathComponent("study.sqlite").path)
        try opened.migrate()
        db = opened
        return opened
    }

    static func friendly(_ error: Error) -> Error {
        if error is DBError || error is DBSettings.LoadError { return error }
        let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        if text.contains("patients.id") {
            return DBError(message: "ID này đã được dùng cho bệnh nhân khác")
        }
        if text.contains("patients.patient_code") {
            return DBError(message: "Mã số bệnh nhân đã tồn tại")
        }
        if text.contains("CHECK constraint failed") {
            return DBError(message: "Dữ liệu không hợp lệ hoặc quá dài")
        }
        return DBError(message: text)
    }

    // MARK: - Row mapping

    private static let patientColumns =
        "id, patient_code, full_name, date_of_birth, gender, address, phone"

    private func patient(from r: Row) throws -> Patient {
        Patient(
            id: try r.int(0),
            code: try r.string(1),
            fullName: try r.string(2),
            dateOfBirth: String(try r.string(3).prefix(10)),
            gender: Gender(rawValue: try r.string(4)) ?? .male,
            address: r.optionalString(5) ?? "",
            phone: r.optionalString(6) ?? ""
        )
    }

    private func record(from r: Row) throws -> PatientRecord {
        PatientRecord(
            id: try r.int(0),
            patientId: try r.int(1),
            category: PhotoCategory(rawValue: try r.string(2)) ?? .patient,
            timePoint: TimePoint(rawValue: try r.string(3)) ?? .before_treatment,
            data: r.optionalString(4) ?? "",
            note: r.optionalString(5) ?? "",
            createdAt: try r.string(6)
        )
    }

    private static let recordColumns = "id, patient_id, category, time_point, data, note, created_at"

    // MARK: - Patients

    func listPatients() async throws -> [Patient] {
        try await perform { db in
            let sql = """
            SELECT p.id, p.patient_code, p.full_name, p.date_of_birth, p.gender, p.address, p.phone,
              COUNT(DISTINCT CASE WHEN r.time_point = 'before_treatment' THEN r.category END),
              COUNT(DISTINCT CASE WHEN r.time_point = 'week_4' THEN r.category END),
              COUNT(DISTINCT CASE WHEN r.time_point = 'week_8' THEN r.category END),
              COUNT(DISTINCT CASE WHEN r.time_point = 'week_12' THEN r.category END)
            FROM patients p LEFT JOIN patient_records r ON r.patient_id = p.id
            GROUP BY p.id ORDER BY p.id ASC
            """
            return try db.query(sql).map { row in
                var p = try self.patient(from: row)
                p.recordCounts = [try row.int(7), try row.int(8), try row.int(9), try row.int(10)]
                return p
            }
        }
    }

    func getPatient(id: Int) async throws -> Patient {
        try await perform { db in
            let r = try db.query("SELECT \(StudyDB.patientColumns) FROM patients WHERE id = ?", [id])
            guard let first = r.first else { throw DBError(message: "Không tìm thấy bệnh nhân") }
            return try self.patient(from: first)
        }
    }

    func createPatient(code: String, fullName: String, dateOfBirth: String, gender: Gender,
                       address: String, phone: String) async throws -> Int {
        try await perform { db in
            // id = current MAX(id) + 1 (not the AUTOINCREMENT counter, which keeps counting past deleted rows).
            _ = try db.query("""
                INSERT INTO patients (id, patient_code, full_name, date_of_birth, gender, address, phone)
                SELECT COALESCE(MAX(id), 0) + 1, ?, ?, ?, ?, ?, ? FROM patients
                """, [code, fullName, dateOfBirth, gender.rawValue, address, phone])
            return db.lastInsertID
        }
    }

    /// Updates every field, including the id. Records follow via ON UPDATE CASCADE.
    func updatePatient(originalId: Int, _ p: Patient) async throws {
        try await perform { db in
            _ = try db.query("""
                UPDATE patients SET id = ?, patient_code = ?, full_name = ?, date_of_birth = ?,
                  gender = ?, address = ?, phone = ?, updated_at = \(StudyDB.nowSQL), dirty = 1
                WHERE id = ?
                """, [p.id, p.code, p.fullName, p.dateOfBirth, p.gender.rawValue, p.address, p.phone, originalId])
            if db.changes == 0 { throw DBError(message: "Không tìm thấy bệnh nhân") }
        }
    }

    /// Deletes the patient (records cascade) and shifts every later patient up by one so ids stay continuous.
    /// Returns image paths of its records so the caller can remove the files.
    func deletePatient(id: Int) async throws -> [String] {
        try await perform { db in
            try db.transaction {
                let paths = try db.query("SELECT data FROM patient_records WHERE patient_id = ? AND category <> 'serum_zinc'", [id])
                    .compactMap { $0.optionalString(0) }
                _ = try db.query("DELETE FROM patients WHERE id = ?", [id])
                // One statement closes the gap. SQLite walks the rowid range in ascending order, so each row moves
                // into the slot just freed by the previous one (no collision); ON UPDATE CASCADE carries the records.
                // Moved rows are marked dirty (updated_at untouched) so the next sync pushes their new ids.
                _ = try db.query("UPDATE patients SET id = id - 1, dirty = 1 WHERE id > ?", [id])
                return paths
            }
        }
    }

    // MARK: - Records

    func listRecords(patientId: Int) async throws -> [PatientRecord] {
        try await perform { db in
            try db.query("SELECT \(StudyDB.recordColumns) FROM patient_records WHERE patient_id = ? ORDER BY created_at ASC, id ASC", [patientId])
                .map { try self.record(from: $0) }
        }
    }

    func addRecord(patientId: Int, category: PhotoCategory, timePoint: TimePoint, data: String, note: String = "") async throws {
        try await perform { db in
            _ = try db.query("""
                INSERT INTO patient_records (id, patient_id, category, time_point, data, note)
                SELECT COALESCE(MAX(id), 0) + 1, ?, ?, ?, ?, ? FROM patient_records
                """, [patientId, category.rawValue, timePoint.rawValue, data, note])
        }
    }

    func deleteRecord(patientId: Int, recordId: Int) async throws {
        try await perform { db in
            _ = try db.query("DELETE FROM patient_records WHERE id = ? AND patient_id = ?", [recordId, patientId])
        }
    }
}
