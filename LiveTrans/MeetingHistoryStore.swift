import Foundation
import SQLite3

struct MeetingHistoryEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let savedAt: Date
}

struct SavedMeeting: Sendable {
    let entry: MeetingHistoryEntry
    let snapshot: MeetingHistorySnapshot
}

actor MeetingHistoryStore {
    static let local = MeetingHistoryStore(databaseURL: URL.applicationSupportDirectory
        .appending(path: "LiveTrans/MeetingHistory/meetings.sqlite3"))

    private let databaseURL: URL

    init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    func list() throws -> [MeetingHistoryEntry] {
        try withDatabase { db in
            try db.withStatement("SELECT id, title, saved_at FROM meetings ORDER BY saved_at DESC, id ASC") { statement in
                var entries: [MeetingHistoryEntry] = []
                while try db.next(statement) {
                    entries.append(try db.entry(statement))
                }
                return entries
            }
        }
    }

    func save(_ snapshot: MeetingHistorySnapshot, title: String) throws -> MeetingHistoryEntry {
        let payload = try JSONEncoder().encode(snapshot)
        let entry = MeetingHistoryEntry(id: UUID(), title: title, savedAt: Date())
        try withDatabase(writing: true) { db in
            try payload.withUnsafeBytes { bytes in
                try db.withStatement("INSERT INTO meetings (id, title, saved_at, snapshot) VALUES (?, ?, ?, ?)") { statement in
                    try db.bind(entry.id.uuidString, at: 1, to: statement)
                    try db.bind(entry.title, at: 2, to: statement)
                    try db.check(sqlite3_bind_double(statement, 3, entry.savedAt.timeIntervalSinceReferenceDate))
                    // The statement is finalized before the borrowed JSON buffer leaves scope.
                    try db.check(sqlite3_bind_blob64(statement, 4, bytes.baseAddress, UInt64(bytes.count), nil))
                    try db.changeOne(statement)
                }
            }
        }
        return entry
    }

    func load(_ id: UUID) throws -> SavedMeeting {
        try withDatabase { db in
            try db.withStatement("SELECT id, title, saved_at, snapshot FROM meetings WHERE id = ?") { statement in
                try db.bind(id.uuidString, at: 1, to: statement)
                guard try db.next(statement) else { throw HistoryError.notFound }
                let entry = try db.entry(statement)
                guard sqlite3_column_type(statement, 3) == SQLITE_BLOB,
                      let bytes = sqlite3_column_blob(statement, 3) else { throw HistoryError.invalidRecord }
                let payload = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 3)))
                return SavedMeeting(entry: entry, snapshot: try JSONDecoder().decode(MeetingHistorySnapshot.self, from: payload))
            }
        }
    }

    func rename(_ confirmed: MeetingHistoryEntry, title: String) throws {
        try withDatabase(writing: true) { db in
            try db.withStatement("UPDATE meetings SET title = ? WHERE id = ? AND title = ?") { statement in
                try db.bind(title, at: 1, to: statement)
                try db.bind(confirmed.id.uuidString, at: 2, to: statement)
                try db.bind(confirmed.title, at: 3, to: statement)
                try db.changeOne(statement)
            }
        }
    }

    func delete(_ confirmed: MeetingHistoryEntry) throws {
        try withDatabase(writing: true) { db in
            try db.withStatement("DELETE FROM meetings WHERE id = ? AND title = ?") { statement in
                try db.bind(confirmed.id.uuidString, at: 1, to: statement)
                try db.bind(confirmed.title, at: 2, to: statement)
                try db.changeOne(statement)
            }
        }
    }

    private func withDatabase<T>(writing: Bool = false, _ body: (HistoryDatabase) throws -> T) throws -> T {
        let directory = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        // 회의 DB와 SQLite 보조 파일이 기기 백업을 통해 외부로 옮겨지지 않게 한다.
        if try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var excluded = directory
            try excluded.setResourceValues(values)
        }
        #endif
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        // Every statement is scoped below. Closing also rolls back any uncommitted transaction.
        defer { sqlite3_close(handle) }
        guard result == SQLITE_OK, let handle else { throw HistoryError.sqlite(String(cString: sqlite3_errmsg(handle))) }
        let db = HistoryDatabase(handle: handle)
        try db.execute(writing ? "BEGIN IMMEDIATE" : "BEGIN")
        try db.prepareSchema()
        let value = try body(db)
        try db.execute("COMMIT")
        return value
    }
}

private struct HistoryDatabase {
    let handle: OpaquePointer

    func prepareSchema() throws {
        let version = try integer("PRAGMA user_version")
        guard version == 0 || version == 1 else { throw HistoryError.unsupportedVersion(version) }
        // SQLite's application ID distinguishes this format from unrelated databases of the same version.
        let historyID: Int64 = 0x4C544D48 // LTMH
        let applicationID = try integer("PRAGMA application_id")
        if version == 1 {
            guard applicationID == historyID else { throw HistoryError.unrecognizedDatabase }
            return
        }
        guard applicationID == 0, try integer("SELECT count(*) FROM sqlite_schema") == 0 else {
            throw HistoryError.unrecognizedDatabase
        }
        try execute("""
            CREATE TABLE meetings (
                id TEXT PRIMARY KEY NOT NULL,
                title TEXT NOT NULL,
                saved_at REAL NOT NULL,
                snapshot BLOB NOT NULL
            ) STRICT
            """)
        try execute("PRAGMA application_id = \(historyID)")
        try execute("PRAGMA user_version = 1")
    }

    func execute(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    private func integer(_ sql: String) throws -> Int64 {
        try withStatement(sql) { statement in
            guard try next(statement) else { throw HistoryError.unrecognizedDatabase }
            return sqlite3_column_int64(statement, 0)
        }
    }

    func withStatement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
        // All callers supply a nonempty SQL statement, so successful preparation returns a handle.
        let prepared = statement!
        defer { sqlite3_finalize(prepared) }
        return try body(prepared)
    }

    func check(_ result: Int32) throws {
        guard result == SQLITE_OK else { throw HistoryError.sqlite(String(cString: sqlite3_errmsg(handle))) }
    }

    func bind(_ text: String, at index: Int32, to statement: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try check(sqlite3_bind_text64(statement, index, text, UInt64(text.utf8.count), transient, UInt8(SQLITE_UTF8)))
    }

    func next(_ statement: OpaquePointer) throws -> Bool {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw HistoryError.sqlite(String(cString: sqlite3_errmsg(handle)))
        }
    }

    func changeOne(_ statement: OpaquePointer) throws {
        guard try !next(statement), sqlite3_changes(handle) == 1 else { throw HistoryError.changeFailed }
    }

    func entry(_ statement: OpaquePointer) throws -> MeetingHistoryEntry {
        func text(_ index: Int32) throws -> String {
            guard sqlite3_column_type(statement, index) == SQLITE_TEXT,
                  let pointer = sqlite3_column_text(statement, index),
                  let value = String(bytes: UnsafeBufferPointer(start: pointer, count: Int(sqlite3_column_bytes(statement, index))),
                                     encoding: .utf8) else { throw HistoryError.invalidRecord }
            return value
        }
        guard let id = UUID(uuidString: try text(0)), sqlite3_column_type(statement, 2) == SQLITE_FLOAT else {
            throw HistoryError.invalidRecord
        }
        return MeetingHistoryEntry(id: id, title: try text(1), savedAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 2)))
    }
}

enum HistoryError: LocalizedError {
    case sqlite(String)
    case unsupportedVersion(Int64)
    case unrecognizedDatabase
    case invalidRecord
    case notFound
    case changeFailed

    var errorDescription: String? {
        switch self {
        case .sqlite(let message): "회의 이력 저장소 오류: \(message)"
        case .unsupportedVersion(let version): "지원하지 않는 회의 이력 버전입니다(\(version))."
        case .unrecognizedDatabase: "회의 이력 저장소 형식이 아닙니다."
        case .invalidRecord: "저장된 회의 기록을 읽을 수 없습니다."
        case .notFound: "해당 회의 기록을 찾을 수 없습니다."
        case .changeFailed: "확인한 뒤 기록이 변경되었거나 삭제되었습니다. 목록에서 대상을 다시 확인해 주세요."
        }
    }
}
