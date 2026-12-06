import Foundation
import PostgresClientKit

/// Direct Postgres access (replaces the Go backend). All work runs on one serial
/// queue; a short-lived connection is opened per operation.
final class StudyDB {
    static let shared = StudyDB()
    private let queue = DispatchQueue(label: "study.db")
    private var settings: DBSettings?
    private var credentialIndex = 0

    struct DBError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // MARK: - Connection

    func perform<T>(_ work: @escaping (Connection) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    let conn = try self.connect()
                    defer { conn.close() }
                    cont.resume(returning: try work(conn))
                } catch {
                    cont.resume(throwing: StudyDB.friendly(error))
                }
            }
        }
    }

    private func connect() throws -> Connection {
        if settings == nil { settings = try DBSettings.load() }
        let s = settings!
        let creds: [Credential] = [
            .scramSHA256(password: s.password),
            .md5Password(password: s.password),
            .cleartextPassword(password: s.password),
            .trust,
        ]
        var lastError: Error = DBError(message: "Không kết nối được cơ sở dữ liệu")
        // Try the credential type that worked last time first.
        let order = Array(credentialIndex..<creds.count) + Array(0..<credentialIndex)
        for i in order {
            var cfg = ConnectionConfiguration()
            cfg.host = s.host
            cfg.port = s.port
            cfg.database = s.database
            cfg.user = s.user
            cfg.ssl = s.useSSL
            cfg.credential = creds[i]
            do {
                let c = try Connection(configuration: cfg)
                credentialIndex = i
                return c
            } catch {
                lastError = error
                if "\(error)".contains("CredentialRequired") { continue }
                throw error
            }
        }
        throw lastError
    }

    static func friendly(_ error: Error) -> Error {
        if error is DBError || error is DBSettings.LoadError { return error }
        let text = "\(error)"
        if text.contains("patients_pkey") {
            return DBError(message: "ID này đã được dùng cho bệnh nhân khác")
        }
        if text.contains("23505") || text.lowercased().contains("duplicate key") {
            return DBError(message: "Mã số bệnh nhân đã tồn tại")
        }
        return DBError(message: text)
    }

    // MARK: - Helpers

    private func rows(_ c: Connection, _ sql: String, _ params: [PostgresValueConvertible?] = []) throws -> [[PostgresValue]] {
        let st = try c.prepareStatement(text: sql)
        defer { st.close() }
        let cur = try st.execute(parameterValues: params)
        defer { cur.close() }
        var out: [[PostgresValue]] = []
        for row in cur { out.append(try row.get().columns) }
        return out
    }

    private static let patientColumns =
        "id, patient_code, full_name, date_of_birth::text, gender::text, address, phone"

    private func patient(from c: [PostgresValue]) throws -> Patient {
        Patient(
            id: try c[0].int(),
            code: try c[1].string(),
            fullName: try c[2].string(),
            dateOfBirth: String(try c[3].string().prefix(10)),
            gender: Gender(rawValue: try c[4].string()) ?? .male,
            address: try c[5].optionalString() ?? "",
            phone: try c[6].optionalString() ?? ""
        )
    }

    private func record(from c: [PostgresValue]) throws -> PatientRecord {
        PatientRecord(
            id: try c[0].int(),
            patientId: try c[1].int(),
            category: PhotoCategory(rawValue: try c[2].string()) ?? .patient,
            timePoint: TimePoint(rawValue: try c[3].string()) ?? .before_treatment,
            data: try c[4].optionalString() ?? "",
            note: try c[5].optionalString() ?? "",
            createdAt: try c[6].string()
        )
    }

    private static let recordColumns =
        "id, patient_id, category::text, time_point::text, data, note, created_at::text"

    // MARK: - Patients

    func listPatients() async throws -> [Patient] {
        try await perform { c in
            let sql = """
            SELECT p.id, p.patient_code, p.full_name, p.date_of_birth::text, p.gender::text, p.address, p.phone,
              COUNT(DISTINCT CASE WHEN r.time_point = 'before_treatment' THEN r.category END),
              COUNT(DISTINCT CASE WHEN r.time_point = 'week_4' THEN r.category END),
              COUNT(DISTINCT CASE WHEN r.time_point = 'week_8' THEN r.category END),
              COUNT(DISTINCT CASE WHEN r.time_point = 'week_12' THEN r.category END)
            FROM patients p LEFT JOIN patient_records r ON r.patient_id = p.id
            GROUP BY p.id ORDER BY p.id ASC
            """
            return try self.rows(c, sql).map { col in
                var p = try self.patient(from: col)
                p.recordCounts = [try col[7].int(), try col[8].int(), try col[9].int(), try col[10].int()]
                return p
            }
        }
    }

    func getPatient(id: Int) async throws -> Patient {
        try await perform { c in
            let r = try self.rows(c, "SELECT \(StudyDB.patientColumns) FROM patients WHERE id = $1", [id])
            guard let first = r.first else { throw DBError(message: "Không tìm thấy bệnh nhân") }
            return try self.patient(from: first)
        }
    }

    func createPatient(code: String, fullName: String, dateOfBirth: String, gender: Gender,
                       address: String, phone: String) async throws -> Int {
        try await perform { c in
            let r = try self.rows(c, """
                INSERT INTO patients (patient_code, full_name, date_of_birth, gender, address, phone)
                VALUES ($1, $2, $3::date, $4::gender_enum, $5, $6) RETURNING id
                """, [code, fullName, dateOfBirth, gender.rawValue, address, phone])
            return try r[0][0].int()
        }
    }

    /// Updates every field, including the id. Records follow via ON UPDATE CASCADE.
    func updatePatient(originalId: Int, _ p: Patient) async throws {
        try await perform { c in
            let r = try self.rows(c, """
                UPDATE patients SET id = $1::bigint, patient_code = $2, full_name = $3, date_of_birth = $4::date,
                  gender = $5::gender_enum, address = $6, phone = $7, updated_at = CURRENT_TIMESTAMP
                WHERE id = $8::bigint RETURNING id
                """, [p.id, p.code, p.fullName, p.dateOfBirth, p.gender.rawValue, p.address, p.phone, originalId])
            if r.isEmpty { throw DBError(message: "Không tìm thấy bệnh nhân") }
        }
    }

    /// Deletes the patient (rows cascade). Returns image paths of its records so the caller can remove the files.
    func deletePatient(id: Int) async throws -> [String] {
        try await perform { c in
            let paths = try self.rows(c, "SELECT data FROM patient_records WHERE patient_id = $1 AND category <> 'serum_zinc'", [id])
                .compactMap { try $0[0].optionalString() }
            _ = try self.rows(c, "DELETE FROM patients WHERE id = $1", [id])
            return paths
        }
    }

    // MARK: - Records

    func listRecords(patientId: Int) async throws -> [PatientRecord] {
        try await perform { c in
            try self.rows(c, "SELECT \(StudyDB.recordColumns) FROM patient_records WHERE patient_id = $1 ORDER BY created_at ASC, id ASC", [patientId])
                .map { try self.record(from: $0) }
        }
    }

    func addRecord(patientId: Int, category: PhotoCategory, timePoint: TimePoint, data: String, note: String = "") async throws {
        try await perform { c in
            _ = try self.rows(c, """
                INSERT INTO patient_records (patient_id, category, time_point, data, note)
                VALUES ($1, $2::photo_category_enum, $3::time_point_enum, $4, $5)
                """, [patientId, category.rawValue, timePoint.rawValue, data, note])
        }
    }

    func deleteRecord(patientId: Int, recordId: Int) async throws {
        try await perform { c in
            _ = try self.rows(c, "DELETE FROM patient_records WHERE id = $1 AND patient_id = $2", [recordId, patientId])
        }
    }
}
