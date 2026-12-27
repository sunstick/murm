import Foundation
import SQLite3

// Compile with Models.swift, Prompts.swift, MurmStore.swift and MurmConfig.swift.
@main
enum NotebookTest {
    static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("murm.db")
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
        INSERT INTO dictionary VALUES('Murm','',1);
        CREATE TABLE snippets(trigger TEXT PRIMARY KEY, expansion TEXT, created_at REAL);
        INSERT INTO snippets VALUES('test','example',1);
        """)
        let store = MurmStore(dbURL: url, freeBytes: { _ in 3_000_000_000 })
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
                                context: "App", style: "code", dictionary: ["Murm"], wav: data,
                                preSnippetText: failure == nil ? "before" : nil, failureStage: failure)
            store.flushRecordings()
            return id
        }
        func files() -> [String] {
            let root = dir.appendingPathComponent("recordings")
            return (FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? [])
                .filter { $0.hasSuffix(".wav") }
        }
        precondition(add("打开 Murm") == 2 && files().count == 1)
        precondition(add("打开 Murm。") == 3 && files().count == 1 && files()[0].hasSuffix("/3.wav"))
        precondition(count("id=2 AND suspected_retry=1 AND audio_path IS NULL") == 1)
        precondition(count("context='App' AND dictionary_json='[\"Murm\"]' AND style='code'") == 2)
        precondition(count("app_version IS NOT NULL AND prompt_version IN (SELECT version FROM prompt_versions) AND pre_snippet_text='before'") == 2)
        exec("UPDATE history SET created_at=0 WHERE id=3")
        policy.enabled = false
        try await store.updateRecordingPolicy(policy)
        precondition(add("different") == 4 && files().isEmpty)
        precondition(count("audio_path IS NOT NULL") == 0)
        precondition(MurmStore(dbURL: url).recentHistory().count == 4)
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
        try runConfigTests()
    }

    static func runConfigTests() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("murm-config-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func readJSON(_ url: URL) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        }

        // 1. Fresh missing file creation (including nested missing parent directory)
        let freshURL = root.appendingPathComponent("nested/config.json")
        let fresh = MurmConfig.load(from: freshURL)
        precondition(fresh.idlePolicyVersion == 2)
        precondition(fresh.llmIdleUnloadOverrideS == nil && fresh.asrIdleUnloadOverrideS == nil)
        precondition(fresh.llmIdleUnloadS == 0 && fresh.asrIdleUnloadS == 0)
        let freshJSON = try readJSON(freshURL)
        precondition(freshJSON["idle_policy_version"] as? Int == 2)
        precondition(freshJSON["llm_idle_unload_s"] == nil && freshJSON["asr_idle_unload_s"] == nil)

        // 2. Force-migration of unversioned and legacy-versioned files
        let legacyCases: [(String, String)] = [
            ("legacy-default", #"{"llm_idle_unload_s":600,"asr_idle_unload_s":1200,"unknown_key":{"a":1},"llm_api_base_url":"https://api.example/v1","llm_api_key":"secret-token","asr_binary":"/tmp/asr","llama_binary":"/tmp/llama","save_recent_audio":false}"#),
            ("legacy-custom", #"{"llm_idle_unload_s":300,"asr_idle_unload_s":900,"unknown_key":{"a":1},"llm_api_base_url":"https://api.example/v1","llm_api_key":"secret-token","asr_binary":"/tmp/asr","llama_binary":"/tmp/llama","save_recent_audio":false}"#),
            ("legacy-zero", #"{"llm_idle_unload_s":0,"asr_idle_unload_s":0,"unknown_key":{"a":1},"llm_api_base_url":"https://api.example/v1","llm_api_key":"secret-token","asr_binary":"/tmp/asr","llama_binary":"/tmp/llama","save_recent_audio":false}"#),
            ("version-0", #"{"idle_policy_version":0,"llm_idle_unload_s":120,"asr_idle_unload_s":240,"unknown_key":{"a":1},"llm_api_base_url":"https://api.example/v1","llm_api_key":"secret-token","asr_binary":"/tmp/asr","llama_binary":"/tmp/llama","save_recent_audio":false}"#),
            ("version-1", #"{"idle_policy_version":1,"llm_idle_unload_s":600,"asr_idle_unload_s":1200,"unknown_key":{"a":1},"llm_api_base_url":"https://api.example/v1","llm_api_key":"secret-token","asr_binary":"/tmp/asr","llama_binary":"/tmp/llama","save_recent_audio":false}"#),
        ]
        for (name, raw) in legacyCases {
            let url = root.appendingPathComponent("\(name).json")
            try Data(raw.utf8).write(to: url)
            let migrated = MurmConfig.load(from: url)
            precondition(migrated.idlePolicyVersion == 2)
            precondition(migrated.llmIdleUnloadOverrideS == nil && migrated.asrIdleUnloadOverrideS == nil)
            precondition(migrated.llmIdleUnloadS == 0 && migrated.asrIdleUnloadS == 0)
            precondition(migrated.llmAPIBaseURL == "https://api.example/v1")
            precondition(migrated.llmAPIKey == "secret-token")
            precondition(migrated.configuredASRBinary == "/tmp/asr")
            precondition(migrated.configuredLlamaBinary == "/tmp/llama")
            precondition(migrated.recordings.enabled == false)

            let onDisk = try readJSON(url)
            precondition(onDisk["idle_policy_version"] as? Int == 2)
            precondition(onDisk["llm_idle_unload_s"] == nil && onDisk["asr_idle_unload_s"] == nil)
            precondition((onDisk["unknown_key"] as? [String: Int]) == ["a": 1])
            precondition(onDisk["llm_api_base_url"] as? String == "https://api.example/v1")
            precondition(onDisk["llm_api_key"] as? String == "secret-token")
            precondition(onDisk["asr_binary"] as? String == "/tmp/asr")
            precondition(onDisk["llama_binary"] as? String == "/tmp/llama")
            precondition(onDisk["save_recent_audio"] as? Bool == false)

            // Idempotent reload
            let bytesAfterFirst = try Data(contentsOf: url)
            let reloaded = MurmConfig.load(from: url)
            precondition(reloaded.llmIdleUnloadS == 0 && reloaded.asrIdleUnloadS == 0)
            let bytesAfterSecond = try Data(contentsOf: url)
            precondition(bytesAfterSecond == bytesAfterFirst)
        }

        // 3. Versioned >= 2 files
        let v2URL = root.appendingPathComponent("v2.json")
        try Data(#"{"idle_policy_version":2,"llm_idle_unload_s":600,"asr_idle_unload_s":1200}"#.utf8).write(to: v2URL)
        let v2 = MurmConfig.load(from: v2URL)
        precondition(v2.idlePolicyVersion == 2 && v2.llmIdleUnloadS == 600 && v2.asrIdleUnloadS == 1200)
        v2.save(to: v2URL)
        let v2Reloaded = MurmConfig.load(from: v2URL)
        precondition(v2Reloaded.llmIdleUnloadS == 600 && v2Reloaded.asrIdleUnloadS == 1200)

        // Decimal precision
        let decURL = root.appendingPathComponent("decimal.json")
        try Data(#"{"idle_policy_version":2,"llm_idle_unload_s":0.5,"asr_idle_unload_s":12.25}"#.utf8).write(to: decURL)
        let dec = MurmConfig.load(from: decURL)
        precondition(dec.llmIdleUnloadOverrideS == 0.5 && dec.asrIdleUnloadOverrideS == 12.25)
        dec.save(to: decURL)
        let decReloaded = MurmConfig.load(from: decURL)
        precondition(decReloaded.llmIdleUnloadS == 0.5 && decReloaded.asrIdleUnloadS == 12.25)

        // Explicit 0 under v2
        let zeroURL = root.appendingPathComponent("v2-zero.json")
        try Data(#"{"idle_policy_version":2,"llm_idle_unload_s":0,"asr_idle_unload_s":0}"#.utf8).write(to: zeroURL)
        let zero = MurmConfig.load(from: zeroURL)
        precondition(zero.llmIdleUnloadOverrideS == 0 && zero.asrIdleUnloadOverrideS == 0)
        zero.save(to: zeroURL)
        let zeroJSON = try readJSON(zeroURL)
        precondition(MurmConfig.parseIdleUnloadSeconds(zeroJSON["llm_idle_unload_s"]) == 0)
        precondition(MurmConfig.parseIdleUnloadSeconds(zeroJSON["asr_idle_unload_s"]) == 0)

        // Setter sanitization
        var setterCfg = MurmConfig()
        setterCfg.llmIdleUnloadS = 45.5
        precondition(setterCfg.llmIdleUnloadOverrideS == 45.5)
        for reset in [0.0, -5.0, Double.nan, Double.infinity, -Double.infinity] {
            setterCfg.llmIdleUnloadS = 10
            setterCfg.llmIdleUnloadS = reset
            precondition(setterCfg.llmIdleUnloadOverrideS == nil && setterCfg.llmIdleUnloadS == 0)
        }

        // Extreme valid finite Double round-trips without trapping on Int conversion
        let hugeURL = root.appendingPathComponent("huge.json")
        var huge = MurmConfig()
        huge.llmIdleUnloadOverrideS = 1e20
        huge.asrIdleUnloadOverrideS = 2.5e20
        huge.save(to: hugeURL)
        let hugeReloaded = MurmConfig.load(from: hugeURL)
        precondition(hugeReloaded.llmIdleUnloadS == 1e20 && hugeReloaded.asrIdleUnloadS == 2.5e20)

        // Future idle_policy_version: 3 preserved across load and stale v2 save
        let v3URL = root.appendingPathComponent("v3.json")
        try Data(#"{"idle_policy_version":3,"llm_idle_unload_s":600,"asr_idle_unload_s":1200,"custom":"keep"}"#.utf8).write(to: v3URL)
        let v3 = MurmConfig.load(from: v3URL)
        precondition(v3.idlePolicyVersion == 3 && v3.llmIdleUnloadS == 600 && v3.asrIdleUnloadS == 1200)
        let stale = MurmConfig()
        precondition(stale.idlePolicyVersion == 2 && stale.llmIdleUnloadOverrideS == nil)
        stale.save(to: v3URL)
        let v3JSON = try readJSON(v3URL)
        precondition(v3JSON["idle_policy_version"] as? Int == 3)
        precondition(MurmConfig.parseIdleUnloadSeconds(v3JSON["llm_idle_unload_s"]) == 600)
        precondition(MurmConfig.parseIdleUnloadSeconds(v3JSON["asr_idle_unload_s"]) == 1200)
        precondition(v3JSON["custom"] as? String == "keep")

        // 4. Invalid idle_policy_version values: never erase keys or rewrite file on load or full save
        let invalidVersions = ["true", "false", #""2""#, "2.5", "null", "-1", "1e30"]
        for (idx, token) in invalidVersions.enumerated() {
            let url = root.appendingPathComponent("invalid-ver-\(idx).json")
            let raw = Data("{\"idle_policy_version\":\(token),\"llm_idle_unload_s\":600,\"asr_idle_unload_s\":1200,\"save_recent_audio\":false,\"llm_api_base_url\":\"https://keep.example\"}".utf8)
            try raw.write(to: url)
            let cfg = MurmConfig.load(from: url)
            precondition(cfg.llmIdleUnloadOverrideS == nil && cfg.asrIdleUnloadOverrideS == nil)
            precondition(cfg.llmIdleUnloadS == 0 && cfg.asrIdleUnloadS == 0)
            precondition(cfg.recordings.enabled == false)
            precondition(cfg.llmAPIBaseURL == "https://keep.example")
            let afterLoad = try Data(contentsOf: url)
            precondition(afterLoad == raw)

            // Loaded full save must refuse rewrite and preserve exact bytes
            cfg.save(to: url)
            let afterLoadedSave = try Data(contentsOf: url)
            precondition(afterLoadedSave == raw)

            // Stale default full save must also refuse rewrite and preserve exact bytes
            MurmConfig().save(to: url)
            let afterStaleSave = try Data(contentsOf: url)
            precondition(afterStaleSave == raw)

            // Narrow unrelated updates remain scoped strictly to their own fields
            var pol = RecordingPolicy()
            pol.enabled = false
            pol.maxMB = 1234
            try pol.save(to: url)
            try MurmConfig.updateLocalLLMModel(repo: "org/narrow", file: "narrow.gguf", at: url)
            let narrowJSON = try readJSON(url)
            precondition(narrowJSON["recent_audio_max_mb"] as? Int == 1234)
            precondition(narrowJSON["llm_gguf_repo"] as? String == "org/narrow")
            precondition(narrowJSON["llm_gguf_file"] as? String == "narrow.gguf")
            precondition(MurmConfig.parseIdlePolicyVersion(in: narrowJSON) == .invalid)
            precondition(MurmConfig.parseIdleUnloadSeconds(narrowJSON["llm_idle_unload_s"]) == 600)
            precondition(MurmConfig.parseIdleUnloadSeconds(narrowJSON["asr_idle_unload_s"]) == 1200)
        }

        // Invalid timer values under v2: rejected, file bytes untouched
        let invalidTimers = ["true", "false", #""60""#, "-5", "null", "[]", "{}", "1e309"]
        for (idx, token) in invalidTimers.enumerated() {
            let url = root.appendingPathComponent("invalid-timer-\(idx).json")
            let raw = Data("{\"idle_policy_version\":2,\"llm_idle_unload_s\":\(token),\"asr_idle_unload_s\":\(token),\"save_recent_audio\":false}".utf8)
            try raw.write(to: url)
            let cfg = MurmConfig.load(from: url)
            precondition(cfg.llmIdleUnloadOverrideS == nil && cfg.asrIdleUnloadOverrideS == nil)
            precondition(cfg.llmIdleUnloadS == 0 && cfg.asrIdleUnloadS == 0)
            precondition(cfg.recordings.enabled == false)
            let afterBytes = try Data(contentsOf: url)
            precondition(afterBytes == raw)
        }

        // Direct unit check on parseIdleUnloadSeconds
        precondition(MurmConfig.parseIdleUnloadSeconds(true) == nil)
        precondition(MurmConfig.parseIdleUnloadSeconds(false) == nil)
        precondition(MurmConfig.parseIdleUnloadSeconds(Double.nan) == nil)
        precondition(MurmConfig.parseIdleUnloadSeconds(Double.infinity) == nil)
        precondition(MurmConfig.parseIdleUnloadSeconds(-Double.infinity) == nil)
        precondition(MurmConfig.parseIdleUnloadSeconds(-0.1) == nil)
        precondition(MurmConfig.parseIdleUnloadSeconds("60") == nil)
        precondition(MurmConfig.parseIdleUnloadSeconds(0) == 0)
        precondition(MurmConfig.parseIdleUnloadSeconds(0.5) == 0.5)

        // Corrupt JSON & non-object JSON fail closed without modifying bytes
        for (name, content) in [("corrupt", "{not valid json"), ("array", "[1,2,3]")] {
            let url = root.appendingPathComponent("\(name).json")
            let raw = Data(content.utf8)
            try raw.write(to: url)
            let cfg = MurmConfig.load(from: url)
            precondition(cfg.recordings.enabled == false)
            precondition(cfg.llmIdleUnloadS == 0 && cfg.asrIdleUnloadS == 0)
            let afterLoad = try Data(contentsOf: url)
            precondition(afterLoad == raw)
            cfg.save(to: url)
            let afterSave = try Data(contentsOf: url)
            precondition(afterSave == raw)
            var threw = false
            do {
                try MurmConfig.patchConfigFile(at: url, createIfMissing: true) { $0["x"] = 1 }
            } catch {
                threw = true
            }
            precondition(threw)
            let afterPatch = try Data(contentsOf: url)
            precondition(afterPatch == raw)
        }

        // patchConfigFile(createIfMissing: false) throws fileNoSuchFile
        var missingThrew = false
        do {
            try MurmConfig.patchConfigFile(at: root.appendingPathComponent("absent.json"), createIfMissing: false) { $0["x"] = 1 }
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            missingThrew = true
        }
        precondition(missingThrew)

        // Read-only directory migration write failure & unreadable file (skip when root)
        if geteuid() != 0 {
            let roDir = root.appendingPathComponent("ro-dir")
            try fm.createDirectory(at: roDir, withIntermediateDirectories: true)
            let roURL = roDir.appendingPathComponent("config.json")
            let roRaw = Data(#"{"llm_idle_unload_s":600,"asr_idle_unload_s":1200,"llm_api_base_url":"https://ro.example","save_recent_audio":false}"#.utf8)
            try roRaw.write(to: roURL)
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path) }

            let roCfg = MurmConfig.load(from: roURL)
            precondition(roCfg.idlePolicyVersion == 2)
            precondition(roCfg.llmIdleUnloadS == 0 && roCfg.asrIdleUnloadS == 0)
            precondition(roCfg.llmAPIBaseURL == "https://ro.example")
            precondition(roCfg.recordings.enabled == false)
            let roAfter = try Data(contentsOf: roURL)
            precondition(roAfter == roRaw)

            let unreadableURL = root.appendingPathComponent("unreadable.json")
            let unreadableRaw = Data(#"{"save_recent_audio":true}"#.utf8)
            try unreadableRaw.write(to: unreadableURL)
            try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableURL.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadableURL.path) }
            let unreadableCfg = MurmConfig.load(from: unreadableURL)
            precondition(unreadableCfg.recordings.enabled == false)
            precondition(unreadableCfg.llmIdleUnloadS == 0 && unreadableCfg.asrIdleUnloadS == 0)
        }

        // 5. Concurrent interleaved stress test starting from an unversioned legacy fixture
        let stressURL = root.appendingPathComponent("stress.json")
        try Data(#"{"llm_idle_unload_s":600,"asr_idle_unload_s":1200,"recent_audio_max_mb":500,"save_recent_audio":false,"custom":"keep","llm_gguf_repo":"org/initial","llm_gguf_file":"initial.gguf"}"#.utf8)
            .write(to: stressURL)
        let nonInitialPairs = (1...10).map { ("org/repo-\($0)", "model-\($0).gguf") }
        let expectedMaxMBs = Set((0..<60).filter { $0 % 3 == 1 }.map { 1000 + $0 })
        let errorBox = LockBox<[Error]>([])
        DispatchQueue.concurrentPerform(iterations: 60) { i in
            do {
                switch i % 3 {
                case 0:
                    let cfg = MurmConfig.load(from: stressURL)
                    precondition(cfg.recordings.enabled == false)
                case 1:
                    var pol = RecordingPolicy()
                    pol.enabled = false
                    pol.maxMB = 1000 + i
                    try pol.save(to: stressURL)
                default:
                    let pair = nonInitialPairs[i % nonInitialPairs.count]
                    try MurmConfig.updateLocalLLMModel(repo: pair.0, file: pair.1, at: stressURL)
                }
            } catch {
                errorBox.mutate { $0.append(error) }
            }
        }
        precondition(errorBox.value.isEmpty)
        let finalStress = try readJSON(stressURL)
        precondition(finalStress["idle_policy_version"] as? Int == 2)
        precondition(finalStress["llm_idle_unload_s"] == nil)
        precondition(finalStress["asr_idle_unload_s"] == nil)
        precondition(finalStress["custom"] as? String == "keep")
        precondition(finalStress["save_recent_audio"] as? Bool == false)
        let maxMB = finalStress["recent_audio_max_mb"] as? Int ?? -1
        precondition(expectedMaxMBs.contains(maxMB), "Expected updated maxMB to survive concurrent migration, got \(maxMB)")
        let repo = finalStress["llm_gguf_repo"] as? String ?? ""
        let file = finalStress["llm_gguf_file"] as? String ?? ""
        precondition(nonInitialPairs.contains { $0.0 == repo && $0.1 == file }, "Expected non-initial model pair to survive concurrent migration, got \(repo)/\(file)")

        print("Config idle policy v2, migration, validation, preservation and concurrency tests passed")
    }
}

private final class LockBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { storage = value }
    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
    func mutate(_ fn: (inout T) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        fn(&storage)
    }
}
