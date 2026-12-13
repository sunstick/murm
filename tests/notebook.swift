import Foundation
import SQLite3

// Compile with Models.swift, Prompts.swift, SottoStore.swift and SottoConfig.swift.
@main
enum NotebookTest {
    static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sotto.db")
        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func exec(_ sql: String) {
            precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        func count(_ condition: String) -> Int32 {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            precondition(sqlite3_prepare_v2(db, "SELECT count(*) FROM history WHERE " + condition, -1, &stmt, nil) == SQLITE_OK)
            precondition(sqlite3_step(stmt) == SQLITE_ROW)
            return sqlite3_column_int(stmt, 0)
        }
        exec("""
        CREATE TABLE history(id INTEGER PRIMARY KEY AUTOINCREMENT, created_at REAL, source TEXT,
            mode TEXT, duration_s REAL, raw_text TEXT, clean_text TEXT, timings_json TEXT, asr_model TEXT, llm_model TEXT);
        INSERT INTO history VALUES(1,0,'stream','clean',2,'old','old','{}','asr',NULL);
        CREATE TABLE dictionary(term TEXT PRIMARY KEY, note TEXT, created_at REAL);
        INSERT INTO dictionary VALUES('Sotto','',1);
        CREATE TABLE snippets(trigger TEXT PRIMARY KEY, expansion TEXT, created_at REAL);
        INSERT INTO snippets VALUES('test','example',1);
        """)
        let store = SottoStore(dbURL: url, freeBytes: { _ in 3_000_000_000 })
        precondition(store.countTerms() == 1 && store.countSnippets() == 1)
        precondition(count("style='default' AND raw_text='old'") == 1)
        let cfgURL = dir.appendingPathComponent("config.json")
        try Data(#"{"other":42}"#.utf8).write(to: cfgURL)
        var policy = RecordingPolicy()
        precondition(policy.days == 180 && policy.maxBytes == 2_000_000_000 && policy.maxFiles == nil)
        policy.maxFiles = 1
        try await store.updateRecordingPolicy(policy)
        let data = Data(repeating: 0, count: 600_000)
        func add(_ raw: String, failure: String? = nil) -> Int {
            let id = store.recordHistory(source: "stream", mode: "clean", durationS: 1, rawText: raw,
                                cleanText: raw, timings: [:], asrModel: "test", llmModel: "test",
                                context: "App", style: "code", dictionary: ["Sotto"], wav: data,
                                preSnippetText: failure == nil ? "before" : nil, failureStage: failure)
            store.flushRecordings()
            return id
        }
        func files() -> [String] {
            let root = dir.appendingPathComponent("recordings")
            return (FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? [])
                .filter { $0.hasSuffix(".wav") }
        }
        precondition(add("打开 Sotto") == 2 && files().count == 1)
        precondition(add("打开 Sotto。") == 3 && files().count == 1 && files()[0].hasSuffix("/3.wav"))
        precondition(count("id=2 AND suspected_retry=1 AND audio_path IS NULL") == 1)
        precondition(count("context='App' AND dictionary_json='[\"Sotto\"]' AND style='code'") == 2)
        precondition(count("app_version IS NOT NULL AND prompt_version IN (SELECT version FROM prompt_versions) AND pre_snippet_text='before'") == 2)
        exec("UPDATE history SET created_at=0 WHERE id=3")
        policy.enabled = false
        try await store.updateRecordingPolicy(policy)
        precondition(add("different") == 4 && files().isEmpty)
        precondition(count("audio_path IS NOT NULL") == 0)
        precondition(SottoStore(dbURL: url).recentHistory().count == 4)
        precondition(count("audio_status='Recording disabled'") == 1)
        policy.enabled = true
        policy.maxFiles = nil
        policy.maxMB = 1
        try await store.updateRecordingPolicy(policy)
        precondition(add("first") == 5)
        precondition(add("second", failure: "llm") == 6)
        let state = await store.storageSnapshot()
        precondition(state.bytes == 600_000 && state.files.map(\.id) == [6])
        precondition(count("id=6 AND failure_stage='llm' AND audio_path IS NOT NULL") == 1)
        precondition(!store.recentHistory().contains { $0.id == 6 })
        policy.reserveMB = 3000
        try await store.updateRecordingPolicy(policy)
        precondition(add("low disk") == 7)
        precondition(count("id=7 AND audio_status LIKE 'Skipped%' AND audio_path IS NULL") == 1)
        precondition(files().count == 1)
        let archive = dir.appendingPathComponent("mistakes/audio")
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        try data.write(to: archive.appendingPathComponent("6.wav"))
        try await store.deleteRecordings(ids: [6])
        let deleted = await store.storageSnapshot()
        precondition(files().isEmpty && deleted.archivedBytes == 600_000 && count("id=6") == 1)
        let cfg = try JSONSerialization.jsonObject(with: Data(contentsOf: cfgURL)) as! [String: Any]
        precondition(cfg["other"] as? Int == 42 && RecordingPolicy(cfg) == policy)
        policy.reserveMB = 1
        policy.maxMB = 2
        try await store.updateRecordingPolicy(policy)
        precondition(add("one") == 8 && add("two") == 9)
        policy.maxMB = 1
        try await store.updateRecordingPolicy(policy)
        precondition(files().count == 1 && files()[0].hasSuffix("/9.wav"))
        print("Notebook migration, versions, retention, disk reserve, deletion and opt-out passed")
    }
}
