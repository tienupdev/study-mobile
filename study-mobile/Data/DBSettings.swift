import Foundation

/// Database settings read at runtime from a `.env` file that is bundled with the
/// app (or, as a fallback, placed in the app's Documents folder via the Files app).
///
/// Expected keys: DB_HOST, DB_PORT, DB_USER, DB_PASSWORD, DB_NAME, DB_SSL_MODE
/// (PUBLIC_DIR is accepted but unused: image paths stored in the DB are resolved
/// relative to the app's Documents folder, e.g. `/public/patients/x.jpg`).
struct DBSettings {
    let host: String
    let port: Int
    let user: String
    let password: String
    let database: String
    let sslMode: String

    /// Anything other than disable/allow/prefer turns TLS on.
    var useSSL: Bool {
        !["", "disable", "allow", "prefer"].contains(sslMode.lowercased())
    }

    enum LoadError: LocalizedError {
        case fileNotFound
        case missingKey(String)

        var errorDescription: String? {
            switch self {
            case .fileNotFound:
                return "Không tìm thấy file .env. Hãy thêm file .env vào app (xem Config/env.example) hoặc chép vào thư mục Documents của app qua ứng dụng Files."
            case .missingKey(let k):
                return "File .env thiếu khóa \(k)."
            }
        }
    }

    static func load() throws -> DBSettings {
        let fm = FileManager.default
        var candidates: [URL] = []
        for name in [".env", "env"] {
            if let u = Bundle.main.url(forResource: name, withExtension: nil) { candidates.append(u) }
        }
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            candidates.append(docs.appendingPathComponent(".env"))
            candidates.append(docs.appendingPathComponent("env"))
        }
        guard let url = candidates.first(where: { fm.fileExists(atPath: $0.path) }),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw LoadError.fileNotFound
        }
        let env = parse(text)

        func need(_ k: String) throws -> String {
            guard let v = env[k], !v.isEmpty else { throw LoadError.missingKey(k) }
            return v
        }
        return DBSettings(
            host: try need("DB_HOST"),
            port: Int(env["DB_PORT"] ?? "") ?? 5432,
            user: try need("DB_USER"),
            password: env["DB_PASSWORD"] ?? "",
            database: try need("DB_NAME"),
            sslMode: env["DB_SSL_MODE"] ?? "disable"
        )
    }

    static func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)) }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            out[key] = value
        }
        return out
    }
}
