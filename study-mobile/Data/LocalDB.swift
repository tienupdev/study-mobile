import Foundation
import SQLite3

/// One result row from SQLite. Values are Int, String or nil (NULL).
struct Row {
    let values: [Any?]

    func int(_ i: Int) throws -> Int {
        guard let v = values[i] as? Int else { throw LocalDB.SQLError(message: "Cột \(i) không phải số nguyên") }
        return v
    }
    func string(_ i: Int) throws -> String {
        guard let v = values[i] as? String else { throw LocalDB.SQLError(message: "Cột \(i) không phải chuỗi") }
        return v
    }
    func optionalInt(_ i: Int) -> Int? { values[i] as? Int }
    func optionalString(_ i: Int) -> String? { values[i] as? String }
}

/// Minimal wrapper over the system SQLite3 library. Not thread-safe by itself:
/// `StudyDB` serialises every call on one queue.
final class LocalDB {
    struct SQLError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private var handle: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Rows changed / last inserted rowid by the most recent `query`.
    private(set) var changes = 0
    private(set) var lastInsertID = 0

    init(path: String) throws {
        var h: OpaquePointer?
        let rc = sqlite3_open_v2(path, &h, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        handle = h
        guard rc == SQLITE_OK else {
            let msg = h.map { String(cString: sqlite3_errmsg($0)) } ?? "Không mở được cơ sở dữ liệu"
            sqlite3_close(h)
            throw SQLError(message: msg)
        }
        sqlite3_busy_timeout(h, 5000)
        // Foreign keys are OFF by default in SQLite; the schema relies on ON UPDATE/DELETE CASCADE.
        try exec("PRAGMA foreign_keys = ON")
        try exec("PRAGMA journal_mode = WAL")
    }

    deinit { sqlite3_close(handle) }

    private func lastError() -> SQLError {
        SQLError(message: String(cString: sqlite3_errmsg(handle)))
    }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw lastError() }
    }

    /// Runs one statement. Supported parameter types: Int, String, nil.
    @discardableResult
    func query(_ sql: String, _ params: [Any?] = []) throws -> [Row] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &st, nil) == SQLITE_OK else { throw lastError() }
        defer { sqlite3_finalize(st) }

        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            guard let p else { sqlite3_bind_null(st, idx); continue }
            switch p {
            case let v as Int: sqlite3_bind_int64(st, idx, Int64(v))
            case let v as String: sqlite3_bind_text(st, idx, v, -1, LocalDB.transient)
            default: throw SQLError(message: "Kiểu tham số không được hỗ trợ")
            }
        }

        var rows: [Row] = []
        let colCount = sqlite3_column_count(st)
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_ROW {
                var vals: [Any?] = []
                for c in 0..<colCount {
                    switch sqlite3_column_type(st, c) {
                    case SQLITE_INTEGER: vals.append(Int(sqlite3_column_int64(st, c)))
                    case SQLITE_TEXT: vals.append(String(cString: sqlite3_column_text(st, c)))
                    case SQLITE_NULL: vals.append(nil)
                    default: vals.append(String(cString: sqlite3_column_text(st, c)))
                    }
                }
                rows.append(Row(values: vals))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw lastError()
            }
        }
        changes = Int(sqlite3_changes(handle))
        lastInsertID = Int(sqlite3_last_insert_rowid(handle))
        return rows
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try exec("COMMIT")
            return result
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    // MARK: - Schema versions (PRAGMA user_version)

    func migrate() throws {
        let version = try query("PRAGMA user_version")[0].int(0)
        if version < 1 {
            try transaction {
                try exec(LocalSchema.v1)
                try exec("PRAGMA user_version = 1")
            }
        }
    }
}

/// SQLite mirror of the PostgreSQL schema in study-be/migrations (000001 + 000002 + 000003, final state).
///
/// PostgreSQL → SQLite mapping, chosen so every value round-trips to Postgres unchanged:
///  - BIGINT identity            → INTEGER PRIMARY KEY AUTOINCREMENT (ids are never reused, like a sequence)
///  - gender_enum, time_point_enum, photo_category_enum → TEXT + CHECK (… IN (…)) with the same labels
///  - DATE                       → TEXT 'YYYY-MM-DD' (validated with date())
///  - TIMESTAMP                  → TEXT 'YYYY-MM-DD HH:MM:SS.mmm' (sorts correctly as text)
///  - VARCHAR(n)                 → TEXT + CHECK (length(x) <= n), because SQLite does NOT enforce VARCHAR
///                                 lengths and the remote would otherwise reject the row at sync time
///  - ON DELETE/UPDATE CASCADE   → same, but needs PRAGMA foreign_keys = ON (set on every connection)
/// Extra, local-only sync bookkeeping: patients.synced_id/dirty, patient_records.synced, sync_deletes, meta.
enum LocalSchema {
    static let v1 = """
    CREATE TABLE patients (
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        patient_code  TEXT NOT NULL CHECK (length(patient_code) <= 50),
        full_name     TEXT NOT NULL CHECK (length(full_name) <= 255),
        date_of_birth TEXT NOT NULL CHECK (date_of_birth GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
                                           AND date(julianday(date_of_birth)) IS date_of_birth),
        gender        TEXT NOT NULL CHECK (gender IN ('male', 'female')),
        address       TEXT,
        phone         TEXT CHECK (phone IS NULL OR length(phone) <= 20),
        created_at    TEXT NOT NULL DEFAULT (strftime('%Y-%m-%d %H:%M:%f', 'now')),
        updated_at    TEXT NOT NULL DEFAULT (strftime('%Y-%m-%d %H:%M:%f', 'now')),
        -- sync bookkeeping (local only)
        synced_id     INTEGER,                    -- id this row has on the remote; NULL = never pushed
        dirty         INTEGER NOT NULL DEFAULT 1, -- 1 = has changes not yet pushed
        CONSTRAINT uk_patients_patient_code UNIQUE (patient_code)
    );
    CREATE INDEX idx_patients_full_name ON patients (full_name);
    CREATE INDEX idx_patients_phone ON patients (phone);

    CREATE TABLE patient_records (
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        patient_id INTEGER NOT NULL,
        category   TEXT NOT NULL DEFAULT 'patient' CHECK (category IN ('patient', 'prescription', 'serum_zinc')),
        time_point TEXT NOT NULL CHECK (time_point IN ('before_treatment', 'week_4', 'week_8', 'week_12')),
        data       TEXT NOT NULL CHECK (length(data) <= 512),
        note       TEXT CHECK (note IS NULL OR length(note) <= 255),
        created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%d %H:%M:%f', 'now')),
        synced     INTEGER NOT NULL DEFAULT 0,    -- 1 = already on the remote (local only)
        CONSTRAINT fk_patient_records_patient
            FOREIGN KEY (patient_id) REFERENCES patients (id) ON DELETE CASCADE ON UPDATE CASCADE
    );
    CREATE INDEX idx_patient_records_patient_time ON patient_records (patient_id, time_point);
    CREATE INDEX idx_patient_records_patient_category_time ON patient_records (patient_id, category, time_point);

    -- Deletions of rows that exist on the remote, replayed on the next sync.
    CREATE TABLE sync_deletes (
        id        INTEGER PRIMARY KEY AUTOINCREMENT,
        kind      TEXT NOT NULL CHECK (kind IN ('patient', 'record')),
        remote_id INTEGER NOT NULL
    );

    CREATE TABLE meta (
        key   TEXT PRIMARY KEY,
        value TEXT NOT NULL
    );

    CREATE TRIGGER trg_patients_sync_delete AFTER DELETE ON patients
    WHEN OLD.synced_id IS NOT NULL
    BEGIN
        INSERT INTO sync_deletes (kind, remote_id) VALUES ('patient', OLD.synced_id);
    END;

    CREATE TRIGGER trg_records_sync_delete AFTER DELETE ON patient_records
    WHEN OLD.synced = 1
    BEGIN
        INSERT INTO sync_deletes (kind, remote_id) VALUES ('record', OLD.id);
    END;
    """
}
