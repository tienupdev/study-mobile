import Foundation
import PostgresClientKit

/// Connection to the remote PostgreSQL (Supabase). Only used by `RemoteSync`;
/// the UI never reads from here. A short-lived connection is opened per operation.
final class RemoteDB {
    static let shared = RemoteDB()
    private let queue = DispatchQueue(label: "study.remote")
    private var settings: DBSettings?
    private var credentialIndex = 0

    func perform<T>(_ work: @escaping (Connection) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    let conn = try self.connect()
                    defer { conn.close() }
                    cont.resume(returning: try work(conn))
                } catch {
                    cont.resume(throwing: RemoteDB.friendly(error))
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
        var lastError: Error = StudyDB.DBError(message: "Không kết nối được máy chủ")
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
        if error is StudyDB.DBError || error is DBSettings.LoadError { return error }
        return StudyDB.DBError(message: "Máy chủ: \(error)")
    }

    /// Runs one statement and returns all rows (empty for statements without a result set).
    @discardableResult
    static func run(_ c: Connection, _ sql: String, _ params: [PostgresValueConvertible?] = []) throws -> [[PostgresValue]] {
        let st = try c.prepareStatement(text: sql)
        defer { st.close() }
        let cur = try st.execute(parameterValues: params)
        defer { cur.close() }
        var out: [[PostgresValue]] = []
        for row in cur { out.append(try row.get().columns) }
        return out
    }
}
