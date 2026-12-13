import Foundation
import SQLite3

/// Native SQLite3 persistence for personal dictionary, voice snippets, and dictation history.
/// Schema is 100% compatible with the existing `~/.sotto/sotto.db`.
final class SottoStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.sunstick.sotto.store")
    private let dbURL: URL
    private var db: OpaquePointer?
    private var policy: RecordingPolicy
    private let freeBytes: @Sendable (URL) -> Int64?
    private static let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")
        + "+" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "local")

    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(dbURL: URL = SottoConfig.dbURL, config: SottoConfig = SottoConfig(),
         freeBytes: @escaping @Sendable (URL) -> Int64? = { url in
             let info = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
             return info?.volumeAvailableCapacity.map { Int64($0) }
         }) {
        self.policy = config.recordings
        self.freeBytes = freeBytes
        self.dbURL = dbURL
        try? FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        queue.sync {
            openAndInitLocked()
        }
        queue.async { [self] in
            if let db {
                sqlite3_exec(db, "UPDATE history SET audio_status='Interrupted' WHERE audio_status='Pending' AND audio_path IS NULL", nil, nil, nil)
                reconcileLocked(db)
                do { try pruneLocked(db) } catch { NSLog("Sotto: recording cleanup failed") }
            }
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private func openAndInitLocked() {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(dbURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            // Per SQLite docs, handle may still be allocated even on open error.
            if let handle {
                sqlite3_close(handle)
            }
            return
        }
        self.db = handle
        sqlite3_busy_timeout(handle, 3000)

        let schema = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS dictionary (
            term TEXT PRIMARY KEY,
            note TEXT DEFAULT '',
            created_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS snippets (
            trigger TEXT PRIMARY KEY,
            expansion TEXT NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS prompt_versions (
            version TEXT PRIMARY KEY, templates_json TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            created_at REAL NOT NULL,
            source TEXT NOT NULL,
            mode TEXT NOT NULL,
            duration_s REAL,
            raw_text TEXT NOT NULL,
            clean_text TEXT NOT NULL,
            timings_json TEXT NOT NULL,
            asr_model TEXT NOT NULL,
            llm_model TEXT
        );
        """
        sqlite3_exec(handle, schema, nil, nil, nil)
        let additions = [
            "context TEXT DEFAULT ''", "style TEXT DEFAULT 'default'", "audio_path TEXT",
            "dictionary_json TEXT DEFAULT '[]'", "suspected_retry INTEGER DEFAULT 0",
            "audio_bytes INTEGER DEFAULT 0", "audio_status TEXT", "failure_stage TEXT",
            "pre_snippet_text TEXT", "app_version TEXT", "prompt_version TEXT",
        ]
        var columns: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA table_info(history)", -1, &columns, nil) == SQLITE_OK,
              let columns else { return }
        var existing = Set<String>()
        while sqlite3_step(columns) == SQLITE_ROW { existing.insert(columnText(columns, 1)) }
        sqlite3_finalize(columns)
        for spec in additions where !existing.contains(String(spec.prefix { $0 != " " })) {
            if sqlite3_exec(handle, "ALTER TABLE history ADD COLUMN \(spec)", nil, nil, nil) != SQLITE_OK {
                NSLog("Sotto: history migration failed for %@", spec)
            }
        }
        sqlite3_exec(handle, "CREATE INDEX IF NOT EXISTS history_audio ON history(id) WHERE audio_path IS NOT NULL", nil, nil, nil)
    }

    // MARK: - Counts (O(1) for periodic telemetry)

    func countTerms() -> Int {
        queue.sync { countRowsLocked(table: "dictionary") }
    }

    func countSnippets() -> Int {
        queue.sync { countRowsLocked(table: "snippets") }
    }

    func countsAsync() async -> (terms: Int, snippets: Int) {
        await withCheckedContinuation { cont in
            queue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: (0, 0))
                    return
                }
                cont.resume(returning: (
                    self.countRowsLocked(table: "dictionary"),
                    self.countRowsLocked(table: "snippets")
                ))
            }
        }
    }

    private func countRowsLocked(table: String) -> Int {
        guard let db else { return 0 }
        let sql = "SELECT COUNT(*) FROM \(table)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: - Dictionary

    func listTerms() -> [DictionaryEntry] {
        queue.sync { listTermsLocked() }
    }

    func listTermsAsync() async -> [DictionaryEntry] {
        await withCheckedContinuation { cont in
            queue.async { [weak self] in
                cont.resume(returning: self?.listTermsLocked() ?? [])
            }
        }
    }

    private func listTermsLocked() -> [DictionaryEntry] {
        guard let db else { return [] }
        let sql = "SELECT term, COALESCE(note, '') FROM dictionary ORDER BY term COLLATE NOCASE"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var out: [DictionaryEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(DictionaryEntry(term: columnText(stmt, 0), note: columnText(stmt, 1)))
        }
        return out
    }

    func addTerm(_ term: String, note: String = "") {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let cleanedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)

        queue.sync {
            guard let db else { return }
            let sql = """
            INSERT INTO dictionary (term, note, created_at) VALUES (?, ?, ?)
            ON CONFLICT(term) DO UPDATE SET note=excluded.note
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, cleaned, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, cleanedNote, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
            _ = sqlite3_step(stmt)
        }
    }

    @discardableResult
    func removeTerm(_ term: String) -> Bool {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        return queue.sync {
            guard let db else { return false }
            let sql = "DELETE FROM dictionary WHERE term = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, cleaned, -1, Self.SQLITE_TRANSIENT)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            return sqlite3_changes(db) > 0
        }
    }

    // MARK: - Snippets

    func listSnippets() -> [SnippetEntry] {
        queue.sync { listSnippetsLocked() }
    }

    func listSnippetsAsync() async -> [SnippetEntry] {
        await withCheckedContinuation { cont in
            queue.async { [weak self] in
                cont.resume(returning: self?.listSnippetsLocked() ?? [])
            }
        }
    }

    private func listSnippetsLocked() -> [SnippetEntry] {
        guard let db else { return [] }
        let sql = "SELECT trigger, expansion FROM snippets ORDER BY trigger COLLATE NOCASE"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var out: [SnippetEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(SnippetEntry(trigger: columnText(stmt, 0), expansion: columnText(stmt, 1)))
        }
        return out
    }

    func addSnippet(trigger: String, expansion: String) {
        let cleaned = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        queue.sync {
            guard let db else { return }
            let sql = """
            INSERT INTO snippets (trigger, expansion, created_at) VALUES (?, ?, ?)
            ON CONFLICT(trigger) DO UPDATE SET expansion=excluded.expansion
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, cleaned, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, expansion, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
            _ = sqlite3_step(stmt)
        }
    }

    @discardableResult
    func removeSnippet(trigger: String) -> Bool {
        let cleaned = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        return queue.sync {
            guard let db else { return false }
            let sql = "DELETE FROM snippets WHERE trigger = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, cleaned, -1, Self.SQLITE_TRANSIENT)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            return sqlite3_changes(db) > 0
        }
    }

    // MARK: - History

    @discardableResult
    func recordHistory(
        source: String,
        mode: String,
        durationS: Double?,
        rawText: String,
        cleanText: String,
        timings: [String: Any],
        asrModel: String,
        llmModel: String?,
        context: String, style: String, dictionary: [String],
        wav: Data, preSnippetText: String?, failureStage: String? = nil
    ) -> Int {
        let timingsJSON: String = {
            if let data = try? JSONSerialization.data(withJSONObject: timings),
               let str = String(data: data, encoding: .utf8)
            {
                return str
            }
            return "{}"
        }()

        return queue.sync {
            guard let db else { return 0 }
            let prompt = Prompts.snapshot
            var insert: OpaquePointer?
            if sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO prompt_versions VALUES (?, ?)", -1, &insert, nil) == SQLITE_OK {
                sqlite3_bind_text(insert, 1, prompt.version, -1, Self.SQLITE_TRANSIENT)
                sqlite3_bind_text(insert, 2, prompt.json, -1, Self.SQLITE_TRANSIENT)
                sqlite3_step(insert)
            }
            sqlite3_finalize(insert)
            let sql = """
            INSERT INTO history (
                created_at, source, mode, duration_s,
                raw_text, clean_text, timings_json, asr_model, llm_model,
                context, style, dictionary_json, app_version, prompt_version,
                pre_snippet_text, failure_stage, audio_status
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'Pending')
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 2, source, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, mode, -1, Self.SQLITE_TRANSIENT)
            if let durationS {
                sqlite3_bind_double(stmt, 4, durationS)
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            sqlite3_bind_text(stmt, 5, rawText, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 6, cleanText, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 7, timingsJSON, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 8, asrModel, -1, Self.SQLITE_TRANSIENT)
            if let llmModel {
                sqlite3_bind_text(stmt, 9, llmModel, -1, Self.SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(stmt, 9)
            }
            let terms = (try? JSONEncoder().encode(dictionary)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            sqlite3_bind_text(stmt, 10, context, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 11, style, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 12, terms, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 13, Self.appVersion, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 14, prompt.version, -1, Self.SQLITE_TRANSIENT)
            if let preSnippetText { sqlite3_bind_text(stmt, 15, preSnippetText, -1, Self.SQLITE_TRANSIENT) }
            if let failureStage { sqlite3_bind_text(stmt, 16, failureStage, -1, Self.SQLITE_TRANSIENT) }
            guard sqlite3_step(stmt) == SQLITE_DONE else { return 0 }
            let id = sqlite3_last_insert_rowid(db)
            markRetryLocked(db, id: id, raw: rawText)
            // Keep WAV I/O off the paste path. Serialize it with settings and cleanup.
            queue.async { [self] in
                if let db = self.db {
                    saveAudioLocked(db, id: id, wav: wav)
                }
            }
            return Int(id)
        }
    }

    private func markRetryLocked(_ db: OpaquePointer, id: Int64, raw: String) {
        var stmt: OpaquePointer?
        let sql = "SELECT id, created_at, raw_text FROM history WHERE id < ? ORDER BY id DESC LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              (0...15).contains(Date().timeIntervalSince1970 - sqlite3_column_double(stmt, 1)) else { return }
        func pairs(_ text: String) -> Set<String> {
            let letters = text.lowercased().filter { $0.isLetter || $0.isNumber }
            return Set(zip(letters, letters.dropFirst()).map { String([$0, $1]) })
        }
        let a = pairs(columnText(stmt, 2)), b = pairs(raw)
        guard !a.isEmpty, 4 * a.intersection(b).count >= a.count + b.count else { return }
        let previous = sqlite3_column_int64(stmt, 0)
        sqlite3_exec(db, "UPDATE history SET suspected_retry=1 WHERE id=\(previous)", nil, nil, nil)
    }

    // MARK: - Recordings (all file and SQL operations run on the store queue)

    private var home: URL { dbURL.deletingLastPathComponent() }
    private var recordings: URL { home.appendingPathComponent("recordings") }

    struct Recording: Identifiable, Sendable {
        let id: Int64
        let date: Date
        let bytes: Int64
        fileprivate let url: URL
    }

    struct StorageSnapshot: Sendable {
        let policy: RecordingPolicy
        let files: [Recording]
        let archivedBytes: Int64
        let available: Int64?
        let lastStatus: String
        var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    }

    func flushRecordings() { queue.sync {} }

    func storageSnapshot() async -> StorageSnapshot {
        await withCheckedContinuation { reply in
            queue.async { [self] in
                let archive = home.appendingPathComponent("mistakes/audio")
                let files = (try? FileManager.default.contentsOfDirectory(
                    at: archive, includingPropertiesForKeys: [.fileSizeKey])) ?? []
                let bytes = files.reduce(Int64(0)) { sum, url in
                    sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
                var status = "No recordings yet"
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                if let db, sqlite3_prepare_v2(db, "SELECT audio_status FROM history WHERE audio_status IS NOT NULL ORDER BY id DESC LIMIT 1",
                                               -1, &stmt, nil) == SQLITE_OK, let stmt, sqlite3_step(stmt) == SQLITE_ROW {
                    status = columnText(stmt, 0)
                }
                reply.resume(returning: StorageSnapshot(
                    policy: policy, files: db.map { recordingsLocked($0) } ?? [],
                    archivedBytes: bytes, available: freeBytes(home),
                    lastStatus: db == nil ? "Database unavailable" : status))
            }
        }
    }

    func updateRecordingPolicy(_ next: RecordingPolicy) async throws {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    try next.save(to: home.appendingPathComponent("config.json"))
                    policy = next
                    if let db { try pruneLocked(db) }
                    reply.resume()
                } catch { reply.resume(throwing: error) }
            }
        }
    }

    /// Use the IDs shown at confirmation time, never a newly recorded file.
    func deleteRecordings(ids: Set<Int64>) async throws {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    guard let db else { throw CocoaError(.fileReadUnknown) }
                    for file in recordingsLocked(db) where ids.contains(file.id) {
                        try removeLocked(db, file: file, status: "Deleted")
                    }
                    reply.resume()
                } catch { reply.resume(throwing: error) }
            }
        }
    }

    private func recordingsLocked(_ db: OpaquePointer) -> [Recording] {
        var stmt: OpaquePointer?
        let sql = "SELECT id, created_at, audio_bytes, audio_path FROM history WHERE audio_path IS NOT NULL ORDER BY id DESC"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        var files: [Recording] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            files.append(Recording(id: sqlite3_column_int64(stmt, 0),
                                   date: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                                   bytes: sqlite3_column_int64(stmt, 2),
                                   url: URL(fileURLWithPath: columnText(stmt, 3))))
        }
        return files
    }

    @discardableResult
    private func setAudioLocked(_ db: OpaquePointer, id: Int64, status: String,
                                url: URL? = nil, size: Int64 = 0) -> Bool {
        var stmt: OpaquePointer?
        let sql = "UPDATE history SET audio_status=?, audio_path=?, audio_bytes=? WHERE id=?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, status, -1, Self.SQLITE_TRANSIENT)
        if let url { sqlite3_bind_text(stmt, 2, url.path, -1, Self.SQLITE_TRANSIENT) }
        sqlite3_bind_int64(stmt, 3, size)
        sqlite3_bind_int64(stmt, 4, id)
        return sqlite3_step(stmt) == SQLITE_DONE && sqlite3_changes(db) == 1
    }

    private func reconcileLocked(_ db: OpaquePointer) {
        for file in recordingsLocked(db) {
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: file.url.path)
                if let bytes = attrs[.size] as? NSNumber, bytes.int64Value != file.bytes {
                    setAudioLocked(db, id: file.id, status: "Saved", url: file.url, size: bytes.int64Value)
                }
            } catch CocoaError.fileReadNoSuchFile {
                setAudioLocked(db, id: file.id, status: "File missing")
            } catch { continue }
        }
    }

    private func removeLocked(_ db: OpaquePointer, file: Recording, status: String) throws {
        let url = file.url
        let folder = url.deletingLastPathComponent()
        guard url.lastPathComponent == "\(file.id).wav",
              folder.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
              folder.resolvingSymlinksInPath().path ==
                  home.resolvingSymlinksInPath().appendingPathComponent("recordings").appendingPathComponent(folder.lastPathComponent).path,
              (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
        else { throw CocoaError(.fileWriteNoPermission) }
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile { }
        guard setAudioLocked(db, id: file.id, status: status) else { throw CocoaError(.fileWriteUnknown) }
    }

    private func pruneLocked(_ db: OpaquePointer, incoming: Int64 = 0) throws {
        let cutoff = Date(timeIntervalSinceNow: -Double(policy.days) * 86400).timeIntervalSince1970
        // Aggregate in SQLite instead of materializing months of URLs on every release.
        let sql = """
        SELECT count(*), coalesce(sum(audio_bytes), 0), min(created_at)
        FROM history WHERE audio_path IS NOT NULL
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
        var count = Int(sqlite3_column_int64(stmt, 0))
        var bytes = sqlite3_column_int64(stmt, 1)
        let oldest = sqlite3_column_double(stmt, 2)
        sqlite3_reset(stmt)
        let maxCount = (policy.maxFiles ?? Int.max) - (incoming > 0 ? 1 : 0)
        let budget = policy.maxBytes - incoming
        guard count > 0, oldest < cutoff || count > maxCount || bytes > budget else { return }

        let files = recordingsLocked(db)
        for file in files.reversed() where file.date.timeIntervalSince1970 < cutoff {
            try removeLocked(db, file: file, status: "Expired")
            count -= 1
            bytes -= file.bytes
        }
        for file in files.reversed() where file.date.timeIntervalSince1970 >= cutoff {
            if count <= maxCount && bytes <= budget { break }
            try removeLocked(db, file: file, status: "Expired")
            count -= 1
            bytes -= file.bytes
        }
    }

    private func saveAudioLocked(_ db: OpaquePointer, id: Int64, wav: Data) {
        let size = Int64(wav.count)
        let skip: String?
        if !policy.enabled || policy.days == 0 || policy.maxFiles == 0 || policy.maxBytes == 0 {
            skip = "Recording disabled"
        } else if size > policy.maxBytes {
            skip = "Recording exceeds storage limit"
        } else if let free = freeBytes(home) {
            skip = free - size < policy.reserveBytes ? "Skipped to protect free disk space" : nil
        } else {
            skip = "Cannot determine free disk space"
        }
        do {
            try pruneLocked(db, incoming: skip == nil ? size : 0)
        } catch {
            setAudioLocked(db, id: id, status: "Recording cleanup failed")
            return
        }
        if let skip {
            setAudioLocked(db, id: id, status: skip)
            return
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let folder = recordings.appendingPathComponent(formatter.string(from: Date()))
        let file = folder.appendingPathComponent("\(id).wav")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            guard folder.resolvingSymlinksInPath().path ==
                    home.resolvingSymlinksInPath().appendingPathComponent("recordings").appendingPathComponent(folder.lastPathComponent).path
            else { throw CocoaError(.fileWriteNoPermission) }
            try wav.write(to: file, options: .withoutOverwriting)
            if !setAudioLocked(db, id: id, status: "Saved", url: file, size: size) {
                try? FileManager.default.removeItem(at: file)
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            setAudioLocked(db, id: id, status: "Could not save recording")
        }
    }

    func recentHistory(limit: Int = 10) -> [HistoryItem] {
        queue.sync { recentHistoryLocked(limit: limit) }
    }

    func recentHistoryAsync(limit: Int = 10) async -> [HistoryItem] {
        await withCheckedContinuation { cont in
            queue.async { [weak self] in
                cont.resume(returning: self?.recentHistoryLocked(limit: limit) ?? [])
            }
        }
    }

    private func recentHistoryLocked(limit: Int) -> [HistoryItem] {
        guard let db else { return [] }
        let sql = """
        SELECT id, created_at, source, mode, duration_s, raw_text, clean_text, timings_json
        FROM history WHERE failure_stage IS NULL ORDER BY id DESC LIMIT ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(max(1, min(100, limit))))
        var items: [HistoryItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = Int(sqlite3_column_int64(stmt, 0))
            let createdAt = sqlite3_column_double(stmt, 1)
            let source = columnText(stmt, 2)
            let mode = columnText(stmt, 3)
            let durationS: Double? = sqlite3_column_type(stmt, 4) == SQLITE_NULL
                ? nil
                : sqlite3_column_double(stmt, 4)
            let rawText = columnText(stmt, 5)
            let cleanText = columnText(stmt, 6)
            let timingsStr = columnText(stmt, 7)

            var decodedTimings: [String: AnyCodableValue]? = nil
            if let data = timingsStr.data(using: .utf8) {
                decodedTimings = try? JSONDecoder().decode([String: AnyCodableValue].self, from: data)
            }

            items.append(
                HistoryItem(
                    id: id,
                    created_at: createdAt,
                    source: source,
                    mode: mode,
                    duration_s: durationS,
                    raw_text: rawText,
                    clean_text: cleanText,
                    timings_ms: decodedTimings
                )
            )
        }
        return items
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cStr)
    }
}
