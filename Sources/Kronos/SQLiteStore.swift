import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(
    -1,
    to: sqlite3_destructor_type.self
)

struct ConversationSummary: Identifiable, Hashable {
    let id: Int64
    let title: String
    let updatedAt: Double
}

struct ProjectSummary: Identifiable, Hashable {
    let id: Int64
    let path: String
    let name: String
    let updatedAt: Double
}

struct StoredMessage: Identifiable, Hashable {
    let id: Int64
    let role: String
    let text: String
    let createdAt: Double
}

actor SQLiteStore {
    enum StoreError: LocalizedError {
        case openFailed
        case execFailed(String)
        case prepareFailed(String)
        case bindFailed(String)
        case stepFailed(String)

        var errorDescription: String? {
            switch self {
            case .openFailed:
                return "Failed to open SQLite database."
            case .execFailed(let msg):
                return "SQLite exec failed: \(msg)"
            case .prepareFailed(let msg):
                return "SQLite prepare failed: \(msg)"
            case .bindFailed(let msg):
                return "SQLite bind failed: \(msg)"
            case .stepFailed(let msg):
                return "SQLite step failed: \(msg)"
            }
        }
    }

    private var db: OpaquePointer?

    init() async throws {
        try openDatabase()
        try createTables()
    }

    func listConversations(projectPath: String) throws -> [ConversationSummary] {
        let projectID = try ensureProject(path: projectPath)
        let sql = """
        SELECT id, title, updated_at
        FROM conversations
        WHERE project_id = ?
        ORDER BY updated_at DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_bind_int64(stmt, 1, projectID) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }

        var rows: [ConversationSummary] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(
                ConversationSummary(
                    id: sqlite3_column_int64(stmt, 0),
                    title: String(cString: sqlite3_column_text(stmt, 1)),
                    updatedAt: sqlite3_column_double(stmt, 2)
                )
            )
        }
        return rows
    }

    func listProjects() throws -> [ProjectSummary] {
        let sql = """
        SELECT id, path, name, updated_at
        FROM projects
        ORDER BY updated_at DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(stmt) }

        var rows: [ProjectSummary] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(
                ProjectSummary(
                    id: sqlite3_column_int64(stmt, 0),
                    path: String(cString: sqlite3_column_text(stmt, 1)),
                    name: String(cString: sqlite3_column_text(stmt, 2)),
                    updatedAt: sqlite3_column_double(stmt, 3)
                )
            )
        }
        return rows
    }

    func createConversation(projectPath: String, title: String? = nil) throws -> ConversationSummary {
        let projectID = try ensureProject(path: projectPath)
        let generatedTitle: String
        if let title {
            generatedTitle = title
        } else {
            generatedTitle = "Chat \(try nextConversationNumber(projectID: projectID))"
        }
        let now = Date().timeIntervalSince1970

        let sql = """
        INSERT INTO conversations (project_id, title, created_at, updated_at)
        VALUES (?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_bind_int64(stmt, 1, projectID) == SQLITE_OK,
              sqlite3_bind_text(stmt, 2, generatedTitle, -1, SQLITE_TRANSIENT) == SQLITE_OK,
              sqlite3_bind_double(stmt, 3, now) == SQLITE_OK,
              sqlite3_bind_double(stmt, 4, now) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw StoreError.stepFailed(lastError())
        }

        let touchProject = "UPDATE projects SET updated_at = ? WHERE id = ?;"
        var touchStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, touchProject, -1, &touchStmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(touchStmt) }
        guard sqlite3_bind_double(touchStmt, 1, now) == SQLITE_OK,
              sqlite3_bind_int64(touchStmt, 2, projectID) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }
        guard sqlite3_step(touchStmt) == SQLITE_DONE else {
            throw StoreError.stepFailed(lastError())
        }

        return ConversationSummary(
            id: sqlite3_last_insert_rowid(db),
            title: generatedTitle,
            updatedAt: now
        )
    }

    func listMessages(conversationID: Int64) throws -> [StoredMessage] {
        let sql = """
        SELECT id, role, text, created_at
        FROM messages
        WHERE conversation_id = ?
        ORDER BY created_at ASC, id ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_bind_int64(stmt, 1, conversationID) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }

        var rows: [StoredMessage] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(
                StoredMessage(
                    id: sqlite3_column_int64(stmt, 0),
                    role: String(cString: sqlite3_column_text(stmt, 1)),
                    text: String(cString: sqlite3_column_text(stmt, 2)),
                    createdAt: sqlite3_column_double(stmt, 3)
                )
            )
        }
        return rows
    }

    func appendMessage(conversationID: Int64, role: String, text: String) throws {
        let now = Date().timeIntervalSince1970
        let insert = """
        INSERT INTO messages (conversation_id, role, text, created_at)
        VALUES (?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, insert, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_bind_int64(stmt, 1, conversationID) == SQLITE_OK,
              sqlite3_bind_text(stmt, 2, role, -1, SQLITE_TRANSIENT) == SQLITE_OK,
              sqlite3_bind_text(stmt, 3, text, -1, SQLITE_TRANSIENT) == SQLITE_OK,
              sqlite3_bind_double(stmt, 4, now) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw StoreError.stepFailed(lastError())
        }

        let touch = "UPDATE conversations SET updated_at = ? WHERE id = ?;"
        var touchStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, touch, -1, &touchStmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(touchStmt) }
        guard sqlite3_bind_double(touchStmt, 1, now) == SQLITE_OK,
              sqlite3_bind_int64(touchStmt, 2, conversationID) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }
        guard sqlite3_step(touchStmt) == SQLITE_DONE else {
            throw StoreError.stepFailed(lastError())
        }

        let touchProject = """
        UPDATE projects
        SET updated_at = ?
        WHERE id = (SELECT project_id FROM conversations WHERE id = ?);
        """
        var projectStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, touchProject, -1, &projectStmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(projectStmt) }
        guard sqlite3_bind_double(projectStmt, 1, now) == SQLITE_OK,
              sqlite3_bind_int64(projectStmt, 2, conversationID) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }
        guard sqlite3_step(projectStmt) == SQLITE_DONE else {
            throw StoreError.stepFailed(lastError())
        }
    }

    func maybeSetConversationTitleFromFirstUserMessage(conversationID: Int64, text: String) throws {
        let countSQL = "SELECT COUNT(*) FROM messages WHERE conversation_id = ?;"
        var countStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, countSQL, -1, &countStmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(countStmt) }
        guard sqlite3_bind_int64(countStmt, 1, conversationID) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }
        guard sqlite3_step(countStmt) == SQLITE_ROW else {
            throw StoreError.stepFailed(lastError())
        }
        let messageCount = sqlite3_column_int64(countStmt, 0)
        guard messageCount == 0 else { return }

        let title = conversationTitle(from: text)
        guard !title.isEmpty else { return }

        let now = Date().timeIntervalSince1970
        let updateSQL = "UPDATE conversations SET title = ?, updated_at = ? WHERE id = ?;"
        var updateStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, updateSQL, -1, &updateStmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(updateStmt) }
        guard sqlite3_bind_text(updateStmt, 1, title, -1, SQLITE_TRANSIENT) == SQLITE_OK,
              sqlite3_bind_double(updateStmt, 2, now) == SQLITE_OK,
              sqlite3_bind_int64(updateStmt, 3, conversationID) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }
        guard sqlite3_step(updateStmt) == SQLITE_DONE else {
            throw StoreError.stepFailed(lastError())
        }
    }

    func deleteConversation(id: Int64) throws {
        let sql = "DELETE FROM conversations WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_int64(stmt, 1, id) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw StoreError.stepFailed(lastError())
        }
    }

    private func openDatabase() throws {
        let fm = FileManager.default
        let appSupport = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = appSupport.appendingPathComponent("Kronos", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("kronos.sqlite")

        if sqlite3_open(dbURL.path, &db) != SQLITE_OK {
            throw StoreError.openFailed
        }
        try exec("PRAGMA foreign_keys = ON;")
    }

    private func createTables() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS projects (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            path TEXT NOT NULL UNIQUE,
            name TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        """)

        try exec("""
        CREATE TABLE IF NOT EXISTS conversations (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            project_id INTEGER NOT NULL,
            title TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE
        );
        """)

        try exec("""
        CREATE TABLE IF NOT EXISTS messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            conversation_id INTEGER NOT NULL,
            role TEXT NOT NULL,
            text TEXT NOT NULL,
            created_at REAL NOT NULL,
            FOREIGN KEY(conversation_id) REFERENCES conversations(id) ON DELETE CASCADE
        );
        """)
    }

    private func ensureProject(path: String) throws -> Int64 {
        if let existing = try lookupProjectID(path: path) {
            return existing
        }
        let now = Date().timeIntervalSince1970
        let name = URL(fileURLWithPath: path).lastPathComponent
        let insert = """
        INSERT INTO projects (path, name, created_at, updated_at)
        VALUES (?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, insert, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_text(stmt, 1, path, -1, SQLITE_TRANSIENT) == SQLITE_OK,
              sqlite3_bind_text(stmt, 2, name, -1, SQLITE_TRANSIENT) == SQLITE_OK,
              sqlite3_bind_double(stmt, 3, now) == SQLITE_OK,
              sqlite3_bind_double(stmt, 4, now) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw StoreError.stepFailed(lastError())
        }
        return sqlite3_last_insert_rowid(db)
    }

    private func lookupProjectID(path: String) throws -> Int64? {
        let sql = "SELECT id FROM projects WHERE path = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_text(stmt, 1, path, -1, SQLITE_TRANSIENT) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return sqlite3_column_int64(stmt, 0)
        }
        return nil
    }

    private func nextConversationNumber(projectID: Int64) throws -> Int64 {
        let sql = "SELECT COUNT(*) FROM conversations WHERE project_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.prepareFailed(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_int64(stmt, 1, projectID) == SQLITE_OK else {
            throw StoreError.bindFailed(lastError())
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw StoreError.stepFailed(lastError())
        }
        return sqlite3_column_int64(stmt, 0) + 1
    }

    private func exec(_ sql: String) throws {
        var error: UnsafeMutablePointer<Int8>?
        if sqlite3_exec(db, sql, nil, nil, &error) != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "Unknown error"
            sqlite3_free(error)
            throw StoreError.execFailed(message)
        }
    }

    private func lastError() -> String {
        if let db {
            return String(cString: sqlite3_errmsg(db))
        }
        return "Unknown SQLite error"
    }

    private func conversationTitle(from text: String) -> String {
        let oneLine = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !oneLine.isEmpty else { return "" }

        let maxLength = 44
        if oneLine.count > maxLength {
            let cutoff = oneLine.index(oneLine.startIndex, offsetBy: maxLength)
            return String(oneLine[..<cutoff]).trimmingCharacters(in: .whitespacesAndNewlines) + "..."
        }
        return oneLine
    }
}
