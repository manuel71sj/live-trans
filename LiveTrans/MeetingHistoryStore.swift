import Foundation
import SQLite3

struct MeetingHistoryEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let savedAt: Date
}

struct MeetingHistorySearchHit: Identifiable, Equatable, Sendable {
    enum Field: String, Sendable {
        case title, source, translation, minutes

        var label: String {
            switch self {
            case .title: "제목"
            case .source: "원문"
            case .translation: "번역"
            case .minutes: "회의록"
            }
        }
    }

    let id: Int64
    let entry: MeetingHistoryEntry
    let field: Field
    let paragraphID: UUID?
    let text: String
}

private let searchFoldingLocale = Locale(identifier: "en_US_POSIX")

private func normalizedSearchText(_ text: String) -> String {
    var folded = text.folding(options: [.caseInsensitive, .widthInsensitive], locale: searchFoldingLocale)
    folded.unicodeScalars.removeAll { $0.properties.isWhitespace }
    return folded.precomposedStringWithCanonicalMapping
}

struct SavedMeeting: Sendable {
    let entry: MeetingHistoryEntry
    var snapshot: MeetingHistorySnapshot
}

actor MeetingHistoryStore {
    static let local = MeetingHistoryStore(databaseURL: URL.applicationSupportDirectory
        .appending(path: "LiveTrans/MeetingHistory/meetings.sqlite3"))

    private let databaseURL: URL
    private var handle: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    isolated deinit {
        if let handle { sqlite3_close(handle) }
    }

    func list() throws -> [MeetingHistoryEntry] {
        try withArchive { db, _ in
            try db.withStatement("SELECT id, title, saved_at FROM meetings ORDER BY saved_at DESC, id ASC") { statement in
                var entries: [MeetingHistoryEntry] = []
                while try db.next(statement) {
                    entries.append(try db.entry(statement))
                }
                return entries
            }
        }
    }

    func search(_ query: String) throws -> [MeetingHistorySearchHit] {
        try Task.checkCancellation()
        let normalized = normalizedSearchText(query)
        guard !normalized.isEmpty else { return [] }
        let useTrigrams = normalized.unicodeScalars.prefix(3).count == 3
        let predicate = useTrigrams
            ? "r.id IN (SELECT rowid FROM history_fts WHERE history_fts MATCH ?)"
            : "instr(r.normalized, ?) > 0"
        // Binding protects the SQL; quoting and escaping protect the literal inside the FTS query language.
        let needle = useTrigrams ? "\"" + normalized.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : normalized
        return try withArchive { db, version in
            try db.prepareSearchIndex(version: version)
            return try db.withStatement("""
                SELECT m.id, m.title, m.saved_at, r.id, r.field, r.paragraph_id, r.display
                FROM history_search_rows r JOIN meetings m ON m.id = r.meeting_id
                WHERE \(predicate)
                ORDER BY m.saved_at DESC, m.id ASC, r.id ASC
                """) { statement in
                try db.bind(needle, at: 1, to: statement)
                var hits: [MeetingHistorySearchHit] = []
                while try db.next(statement) {
                    try Task.checkCancellation()
                    guard let field = MeetingHistorySearchHit.Field(rawValue: try db.text(statement, 4)) else {
                        throw HistoryError.invalidRecord
                    }
                    let paragraphID: UUID?
                    if sqlite3_column_type(statement, 5) == SQLITE_NULL {
                        paragraphID = nil
                    } else {
                        guard let id = UUID(uuidString: try db.text(statement, 5)) else { throw HistoryError.invalidRecord }
                        paragraphID = id
                    }
                    hits.append(MeetingHistorySearchHit(id: sqlite3_column_int64(statement, 3),
                                                        entry: try db.entry(statement), field: field,
                                                        paragraphID: paragraphID, text: try db.text(statement, 6)))
                }
                return hits
            }
        }
    }

    func rebuildSearchIndex() throws {
        try withArchive(writing: true) { db, version in
            try db.prepareSearchIndex(version: version, rebuild: true)
        }
    }

    func save(_ snapshot: MeetingHistorySnapshot, title: String) throws -> MeetingHistoryEntry {
        let payload = try encoder.encode(snapshot)
        let entry = MeetingHistoryEntry(id: UUID(), title: title, savedAt: Date())
        try withArchive(writing: true) { db, version in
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
            if version == 2 { try db.index(SavedMeeting(entry: entry, snapshot: snapshot)) }
        }
        return entry
    }

    func load(_ id: UUID) throws -> SavedMeeting {
        try withArchive { db, _ in
            guard let meeting = try db.load(id) else { throw HistoryError.notFound }
            return meeting
        }
    }

    /// 읽기 트랜잭션 하나에서 명시적으로 선택된 보관본만 과거순으로 반환한다.
    func loadSelected(_ ids: Set<UUID>) throws -> [SavedMeeting] {
        guard !ids.isEmpty else { return [] }
        return try withArchive { db, _ in
            try db.withStatement(HistoryDatabase.selectMeeting) { statement in
                var meetings: [SavedMeeting] = []
                meetings.reserveCapacity(ids.count)
                for id in ids {
                    try Task.checkCancellation()
                    if let meeting = try db.load(id, using: statement) { meetings.append(meeting) }
                    try db.check(sqlite3_reset(statement))
                }
                meetings.sort {
                    if $0.entry.savedAt != $1.entry.savedAt { return $0.entry.savedAt < $1.entry.savedAt }
                    return $0.entry.id.uuidString < $1.entry.id.uuidString
                }
                return meetings
            }
        }
    }

    func amendmentSource(meetingID: UUID, target: MeetingHistoryAmendment.Target) throws -> MeetingHistoryAmendment.Source {
        try withArchive { db, _ in
            guard let meeting = try db.load(meetingID) else { throw MeetingHistoryAmendment.AmendmentError.missingTarget }
            return try .init(entry: meeting.entry, target: target, text: meeting.snapshot.locate(target).text)
        }
    }

    func applyAmendment(_ proposal: MeetingHistoryAmendment.Proposal) throws -> SavedMeeting {
        try applyAmendments(CollectionOfOne(proposal), meetingID: proposal.base.entry.id)
    }

    func applyRetranscription(_ draft: MeetingRetranscription.Draft, selected: Set<UUID>) throws -> SavedMeeting {
        let proposals = draft.changes.compactMap { selected.contains($0.id) ? $0.proposal : nil }
        guard !proposals.isEmpty, proposals.count == selected.count else {
            throw MeetingRetranscription.RevisionError.emptySelection
        }
        return try applyAmendments(proposals, meetingID: draft.entryID, sessionID: draft.sessionID)
    }

    private func applyAmendments(_ proposals: some Collection<MeetingHistoryAmendment.Proposal>, meetingID id: UUID,
                                 sessionID: UUID? = nil) throws -> SavedMeeting {
        try withArchive(writing: true) { db, version in
            guard var meeting = try db.load(id), sessionID == nil || meeting.snapshot.sessionID == sessionID else {
                throw MeetingHistoryAmendment.AmendmentError.missingTarget
            }
            for proposal in proposals {
                try Task.checkCancellation()
                guard proposal.base.entry.id == id else { throw MeetingHistoryAmendment.AmendmentError.missingTarget }
                let location = try meeting.snapshot.apply(proposal)
                if version == 2 { try db.index(meeting, replacing: location) }
            }
            try db.writeSnapshot(meeting)
            try Task.checkCancellation()
            return meeting
        }
    }

    func setSpeakerName(_ name: String?, meetingID: UUID, paragraphID: UUID, expected: String?) throws -> SavedMeeting {
        try withArchive(writing: true) { db, _ in
            guard var meeting = try db.load(meetingID) else { throw HistoryError.notFound }
            try meeting.snapshot.setSpeakerName(name, paragraph: paragraphID, expected: expected)
            // 화자명은 원문이나 검색 색인의 일부가 아니다.
            try db.writeSnapshot(meeting)
            return meeting
        }
    }

    func rename(_ confirmed: MeetingHistoryEntry, title: String) throws {
        try withArchive(writing: true) { db, version in
            try db.withStatement("UPDATE meetings SET title = ? WHERE id = ? AND title = ?") { statement in
                try db.bind(title, at: 1, to: statement)
                try db.bind(confirmed.id.uuidString, at: 2, to: statement)
                try db.bind(confirmed.title, at: 3, to: statement)
                try db.changeOne(statement)
            }
            if version == 2 {
                try db.withStatement("UPDATE history_search_rows SET display = ?, normalized = ? WHERE meeting_id = ? AND field = 'title'") { statement in
                    try db.bind(title, at: 1, to: statement)
                    try db.bind(normalizedSearchText(title), at: 2, to: statement)
                    try db.bind(confirmed.id.uuidString, at: 3, to: statement)
                    try db.changeOne(statement, or: .incompleteSearchIndex)
                }
            }
        }
    }

    func delete(_ confirmed: MeetingHistoryEntry) throws {
        try withArchive(writing: true) { db, _ in
            try db.withStatement("DELETE FROM meetings WHERE id = ? AND title = ?") { statement in
                try db.bind(confirmed.id.uuidString, at: 1, to: statement)
                try db.bind(confirmed.title, at: 2, to: statement)
                try db.changeOne(statement)
            }
        }
    }

    private func closeConnection() {
        if let handle {
            sqlite3_close(handle)
            self.handle = nil
        }
    }

    private func openDatabase() throws -> HistoryDatabase {
        if let handle {
            return HistoryDatabase(handle: handle, encoder: encoder, decoder: decoder)
        }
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
        var newHandle: OpaquePointer?
        let result = sqlite3_open_v2(databaseURL.path, &newHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard result == SQLITE_OK, let opened = newHandle else {
            let message = String(cString: sqlite3_errmsg(newHandle))
            sqlite3_close(newHandle)
            throw HistoryError.sqlite(message)
        }
        let db = HistoryDatabase(handle: opened, encoder: encoder, decoder: decoder)
        do {
            try db.execute("PRAGMA foreign_keys = ON")
        } catch {
            sqlite3_close(opened)
            throw error
        }
        self.handle = opened
        return db
    }

    private func withArchive<T>(writing: Bool = false, _ body: (HistoryDatabase, Int64) throws -> T) throws -> T {
        let db = try openDatabase()
        do {
            try db.execute(writing ? "BEGIN IMMEDIATE" : "BEGIN")
            let value = try body(db, db.prepareArchive())
            try db.execute("COMMIT")
            return value
        } catch {
            if sqlite3_get_autocommit(db.handle) == 0 {
                if (try? db.execute("ROLLBACK")) == nil || sqlite3_get_autocommit(db.handle) == 0 {
                    closeConnection()
                }
            }
            switch error {
            case HistoryError.sqlite, HistoryError.unsupportedVersion, HistoryError.unrecognizedDatabase:
                closeConnection()
            default:
                break
            }
            throw error
        }
    }
}

private struct HistoryDatabase {
    let handle: OpaquePointer
    let encoder: JSONEncoder
    let decoder: JSONDecoder
    static let selectMeeting = "SELECT id, title, saved_at, snapshot FROM meetings WHERE id = ?"

    func load(_ id: UUID) throws -> SavedMeeting? {
        try withStatement(Self.selectMeeting) { try load(id, using: $0) }
    }

    func writeSnapshot(_ meeting: SavedMeeting) throws {
        let payload = try encoder.encode(meeting.snapshot)
        try payload.withUnsafeBytes { bytes in
            try withStatement("UPDATE meetings SET snapshot = ? WHERE id = ?") { statement in
                try check(sqlite3_bind_blob64(statement, 1, bytes.baseAddress, UInt64(bytes.count), nil))
                try bind(meeting.entry.id.uuidString, at: 2, to: statement)
                try changeOne(statement)
            }
        }
    }

    func load(_ id: UUID, using statement: OpaquePointer) throws -> SavedMeeting? {
        try bind(id.uuidString, at: 1, to: statement)
        guard try next(statement) else { return nil }
        return try savedMeeting(statement)
    }

    // 원본 기록은 검색 색인의 이전이나 재생성이 실패해도 v1에서 계속 열 수 있다.
    func prepareArchive() throws -> Int64 {
        let version = try integer("PRAGMA user_version")
        guard (0...2).contains(version) else { throw HistoryError.unsupportedVersion(version) }
        // SQLite's application ID distinguishes this format from unrelated databases of the same version.
        let historyID: Int64 = 0x4C544D48 // LTMH
        let applicationID = try integer("PRAGMA application_id")
        if version == 0 {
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
            try execute("PRAGMA application_id = \(historyID); PRAGMA user_version = 1")
            return 1
        }
        guard applicationID == historyID else { throw HistoryError.unrecognizedDatabase }
        return version
    }

    func prepareSearchIndex(version: Int64, rebuild: Bool = false) throws {
        try Task.checkCancellation()
        if version == 2 {
            guard rebuild else { return }
            // Dropping the content table also drops its index and triggers. Never drop the archive.
            try execute("DROP TABLE IF EXISTS history_search_rows; DROP TABLE IF EXISTS history_fts")
        }
        try execute("""
            CREATE TABLE history_search_rows (
                id INTEGER PRIMARY KEY,
                meeting_id TEXT NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
                field TEXT NOT NULL,
                paragraph_id TEXT,
                display TEXT NOT NULL,
                normalized TEXT NOT NULL
            ) STRICT;
            CREATE INDEX history_search_meeting_field ON history_search_rows(meeting_id, field);
            CREATE VIRTUAL TABLE history_fts USING fts5(
                normalized, content='history_search_rows', content_rowid='id', tokenize='trigram case_sensitive 1'
            );
            CREATE TRIGGER history_search_insert AFTER INSERT ON history_search_rows BEGIN
                INSERT INTO history_fts(rowid, normalized) VALUES (new.id, new.normalized);
            END;
            CREATE TRIGGER history_search_delete AFTER DELETE ON history_search_rows BEGIN
                INSERT INTO history_fts(history_fts, rowid, normalized) VALUES ('delete', old.id, old.normalized);
            END;
            CREATE TRIGGER history_search_update AFTER UPDATE OF normalized ON history_search_rows
            WHEN old.normalized != new.normalized BEGIN
                INSERT INTO history_fts(history_fts, rowid, normalized) VALUES ('delete', old.id, old.normalized);
                INSERT INTO history_fts(rowid, normalized) VALUES (new.id, new.normalized);
            END;
            """)
        try withStatement("SELECT id, title, saved_at, snapshot FROM meetings ORDER BY rowid") { statement in
            while try next(statement) {
                try Task.checkCancellation()
                try index(savedMeeting(statement))
            }
        }
        if version != 2 { try execute("PRAGMA user_version = 2") }
    }

    func index(_ meeting: SavedMeeting, replacing location: MeetingHistorySnapshot.AmendmentLocation? = nil) throws {
        if let location {
            let predicate: String
            let paragraphID: UUID?
            switch location {
            case .paragraph(let index):
                predicate = "field IN ('source', 'translation') AND paragraph_id = ?"
                paragraphID = meeting.snapshot.paragraphs[index].id
            case .minutes:
                // v2 회의록 색인은 항목 ID 없이 담당자·기한도 포함하므로 이 보관본의 회의록만 교체한다.
                predicate = "field = 'minutes'"
                paragraphID = nil
            }
            try withStatement("DELETE FROM history_search_rows WHERE meeting_id = ? AND \(predicate)") { statement in
                try bind(meeting.entry.id.uuidString, at: 1, to: statement)
                if let paragraphID { try bind(paragraphID.uuidString, at: 2, to: statement) }
                _ = try next(statement)
            }
        }
        try withStatement("INSERT INTO history_search_rows(meeting_id, field, paragraph_id, display, normalized) VALUES (?, ?, ?, ?, ?)") { statement in
            // sqlite3_reset retains the bindings, so the meeting key is bound just once for this copy.
            try bind(meeting.entry.id.uuidString, at: 1, to: statement)
            func insert(_ field: MeetingHistorySearchHit.Field, _ display: String, paragraphID: UUID? = nil) throws {
                let normalized = normalizedSearchText(display)
                guard field == .title || !normalized.isEmpty else { return }
                try bind(field.rawValue, at: 2, to: statement)
                if let paragraphID {
                    try bind(paragraphID.uuidString, at: 3, to: statement)
                } else {
                    try check(sqlite3_bind_null(statement, 3))
                }
                try bind(display, at: 4, to: statement)
                try bind(normalized, at: 5, to: statement)
                try changeOne(statement)
                try check(sqlite3_reset(statement))
            }

            func insertParagraph(_ paragraph: MeetingHistorySnapshot.Paragraph) throws {
                try insert(.source, paragraph.effectiveSource, paragraphID: paragraph.id)
                if paragraph.status != .original, !paragraph.isTranslationOutdated, let translation = paragraph.translation {
                    try insert(.translation, translation, paragraphID: paragraph.id)
                }
            }

            switch location {
            case .paragraph(let index):
                try insertParagraph(meeting.snapshot.paragraphs[index])
                return
            case .minutes:
                break
            case nil:
                try insert(.title, meeting.entry.title)
                for paragraph in meeting.snapshot.paragraphs { try insertParagraph(paragraph) }
            }
            if let minutes = meeting.snapshot.minutes {
                for item in minutes.items {
                    try insert(.minutes, item.text)
                    if item.section == .actions {
                        if !item.assignee.isEmpty { try insert(.minutes, item.assignee) }
                        if !item.due.isEmpty { try insert(.minutes, item.due) }
                    }
                }
            }
        }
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

    func changeOne(_ statement: OpaquePointer, or error: HistoryError = .changeFailed) throws {
        guard try !next(statement), sqlite3_changes(handle) == 1 else { throw error }
    }

    func text(_ statement: OpaquePointer, _ index: Int32) throws -> String {
        guard sqlite3_column_type(statement, index) == SQLITE_TEXT,
              let pointer = sqlite3_column_text(statement, index),
              let value = String(bytes: UnsafeBufferPointer(start: pointer, count: Int(sqlite3_column_bytes(statement, index))),
                                 encoding: .utf8) else { throw HistoryError.invalidRecord }
        return value
    }

    func entry(_ statement: OpaquePointer) throws -> MeetingHistoryEntry {
        guard let id = UUID(uuidString: try text(statement, 0)), sqlite3_column_type(statement, 2) == SQLITE_FLOAT else {
            throw HistoryError.invalidRecord
        }
        return MeetingHistoryEntry(id: id, title: try text(statement, 1), savedAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 2)))
    }

    func savedMeeting(_ statement: OpaquePointer) throws -> SavedMeeting {
        let entry = try entry(statement)
        guard sqlite3_column_type(statement, 3) == SQLITE_BLOB,
              let bytes = sqlite3_column_blob(statement, 3) else { throw HistoryError.invalidRecord }
        let payload = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 3)))
        return SavedMeeting(entry: entry, snapshot: try decoder.decode(MeetingHistorySnapshot.self, from: payload))
    }
}

enum HistoryError: LocalizedError {
    case sqlite(String)
    case unsupportedVersion(Int64)
    case unrecognizedDatabase
    case invalidRecord
    case notFound
    case changeFailed
    case incompleteSearchIndex

    var errorDescription: String? {
        switch self {
        case .sqlite(let message): "회의 이력 저장소 오류: \(message)"
        case .unsupportedVersion(let version): "지원하지 않는 회의 이력 버전입니다(\(version))."
        case .unrecognizedDatabase: "회의 이력 저장소 형식이 아닙니다."
        case .invalidRecord: "저장된 회의 기록을 읽을 수 없습니다."
        case .notFound: "해당 회의 기록을 찾을 수 없습니다."
        case .changeFailed: "확인한 뒤 기록이 변경되었거나 삭제되었습니다. 목록에서 대상을 다시 확인해 주세요."
        case .incompleteSearchIndex: "이력 검색에서 색인을 다시 만든 뒤 제목을 변경해 주세요."
        }
    }
}
