import Foundation
import SQLite3
import CryptoKit

enum Refine {
    typealias Row = [String: Any]
    static let home = SottoConfig.sottoHome.resolvingSymlinksInPath()
    static let index = home.appendingPathComponent("mistakes.jsonl")
    static let audio = home.appendingPathComponent("mistakes/audio")
    static let fm = FileManager.default

    static func json(_ row: Row) throws -> Data {
        try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func object(_ data: Data) throws -> Row {
        guard let row = try JSONSerialization.jsonObject(with: data) as? Row else { throw BenchError("Expected object") }
        return row
    }

    static func history(id: Int64?, days: Int) throws -> [Row] {
        var db: OpaquePointer?, stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }
        guard sqlite3_open_v2(SottoConfig.dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw BenchError("Cannot open Sotto history")
        }
        let query = id == nil
            ? "SELECT id,created_at,audio_path,audio_status,duration_s,failure_stage FROM history WHERE created_at>=? ORDER BY id"
            : "SELECT * FROM history WHERE id=?"
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { throw BenchError("Requires notebook V1") }
        if let id { sqlite3_bind_int64(stmt, 1, id) }
        else { sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970 - Double(days) * 86400) }
        var rows = [Row]()
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return rows
            case SQLITE_ROW: break
            default: throw BenchError("History read failed")
            }
            var row = Row()
            for i in 0..<sqlite3_column_count(stmt) {
                let key = String(cString: sqlite3_column_name(stmt, i))
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: row[key] = sqlite3_column_int64(stmt, i)
                case SQLITE_FLOAT: row[key] = sqlite3_column_double(stmt, i)
                case SQLITE_TEXT: row[key] = String(cString: sqlite3_column_text(stmt, i))
                default: row[key] = NSNull()
                }
            }
            if let path = row["audio_path"] as? String, let key = row["id"] as? Int64 {
                let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                if url.deletingLastPathComponent().deletingLastPathComponent().path != home.appendingPathComponent("recordings").path
                    || url.lastPathComponent != "\(key).wav" || !fm.isReadableFile(atPath: url.path) {
                    row["audio_path"] = NSNull()
                }
            }
            if let text = row.removeValue(forKey: "dictionary_json") as? String {
                row["dictionary"] = try JSONDecoder().decode([String].self, from: Data(text.utf8))
            }
            rows.append(row)
        }
    }

    static func run(_ args: [String]) async throws {
        switch args.first {
        case "preview", "list":
            guard args.count <= 2, let days = Int(args.dropFirst().first ?? "30"), days > 0 else { throw BenchError("Expected positive days") }
            let rows = try history(id: nil, days: days)
            if args.first == "list" {
                for row in rows { print(String(decoding: try json(row), as: UTF8.self)) }
            } else {
                let seconds = rows.reduce(0.0) { $0 + ($1["duration_s"] as? Double ?? 0) }
                let missing = rows.filter { !($0["audio_path"] is String) }
                print("Total \(rows.count), available \(rows.count - missing.count), duration \(number(seconds)) s")
                print("Missing", Dictionary(grouping: missing) { $0["audio_status"] as? String ?? "unknown" }.mapValues(\.count))
                print("Failures", Dictionary(grouping: rows.compactMap { $0["failure_stage"] as? String }) { $0 }.mapValues(\.count))
            }
        case "show", "archive":
            guard args.count >= 2, let id = Int64(args[1]), let row = try history(id: id, days: 0).first else {
                throw BenchError("Expected existing history ID")
            }
            if args[0] == "show" {
                let visible = row.filter { ["id","mode","style","raw_text","pre_snippet_text","clean_text","failure_stage"].contains($0.key) }
                print(String(decoding: try json(visible), as: UTF8.self))
            } else {
                guard args.count == 3 else { throw BenchError("Expected review file") }
                try archive(row, review: object(Data(contentsOf: URL(fileURLWithPath: args[2]))))
            }
        case "replay": try await replay(Array(args.dropFirst()))
        default: throw BenchError("Expected preview, list, show, archive or replay")
        }
    }

    static func cases() throws -> [Row] {
        guard fm.fileExists(atPath: index.path) else { return [] }
        return try Data(contentsOf: index).split(separator: 10).map { try object(Data($0)) }
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func archive(_ source: Row, review: Row) throws {
        func present(_ key: String) -> Bool {
            guard let value = review[key] as? String else { return false }
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let control = review["control"] as? Bool == true
        guard present("reviewer"), review["confidence"] as? String == "high",
              (present("asr") || present("llm")) != control, review["terms"] is [String],
              !present("llm") || ((source["mode"] as? String ?? "").hasPrefix("clean")
                && source["pre_snippet_text"] is String),
              !(present("asr") || control) || (present("silver_expected") && source["audio_path"] is String)
        else { throw BenchError("Expected confirmed review with evidence. See bench/README.md") }

        let lock = open(home.appendingPathComponent(".archive.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw BenchError("Cannot open archive lock") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw BenchError("Cannot lock archive") }
        var rows = try cases()
        let match = rows.firstIndex {
            $0["id"] as? NSNumber == source["id"] as? NSNumber && $0["created_at"] as? Double == source["created_at"] as? Double
        }
        var row = source
        if let match {
            row = rows[match]
            if let last = row["judge"] as? Row {
                if try json(last) == json(review) {
                    if let hash = row["sha256"] as? String {
                        let file = audio.appendingPathComponent(hash + ".wav")
                        guard hash.count == 64, hash.allSatisfy(\.isHexDigit),
                              file.resolvingSymlinksInPath().path == file.path,
                              try digest(Data(contentsOf: file)) == hash else { throw BenchError("Damaged archive") }
                    }
                    print("Already archived")
                    return
                }
                row["reviews"] = (row["reviews"] as? [Row] ?? []) + [last]
            }
        }
        if let path = source["audio_path"] as? String {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            let hash = digest(bytes)
            guard bytes.starts(with: Data("RIFF".utf8)), bytes.dropFirst(8).starts(with: Data("WAVE".utf8)),
                  (row["sha256"] as? String ?? hash) == hash,
                  audio.resolvingSymlinksInPath().path == audio.path else { throw BenchError("Unexpected recording or directory") }
            try fm.createDirectory(at: audio, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let target = audio.appendingPathComponent(hash + ".wav")
            if !fm.fileExists(atPath: target.path) { try bytes.write(to: target, options: .withoutOverwriting) }
            guard target.resolvingSymlinksInPath().path == target.path, try Data(contentsOf: target) == bytes else {
                throw BenchError("Archive verification failed")
            }
            row["audio_path"] = target.path
            row["sha256"] = hash
        }
        row["judge"] = review
        row["silver_expected"] = review["silver_expected"]
        row["reviewed_at"] = Date().timeIntervalSince1970
        if let match { rows[match] = row } else { rows.append(row) }
        var data = Data()
        for record in rows { data.append(try json(record)); data.append(10) }
        try data.write(to: index, options: .atomic)
        print("Archived. Total \(rows.count)")
    }
}

extension Refine {
    static func replay(_ args: [String]) async throws {
        guard let mode = args.first, ["asr", "llm", "e2e"].contains(mode) else { throw BenchError("Expected asr, llm or e2e") }
        var model: String?, gguf: String?, limit = Int.max
        var ids = Set<Int64>()
        var options = args.dropFirst().makeIterator()
        while let key = options.next() {
            guard let value = options.next() else { throw BenchError("Missing value") }
            switch key {
            case "--id":
                guard let id = Int64(value), id > 0 else { throw BenchError("Expected positive ID") }
                ids.insert(id)
            case "--asr": model = value
            case "--gguf": gguf = value
            case "--limit":
                guard let n = Int(value), n > 0 else { throw BenchError("Expected positive limit") }
                limit = n
            default: throw BenchError("Unknown option \(key)")
            }
        }
        let rows = try cases().filter {
            ids.isEmpty || ids.contains(($0["id"] as? NSNumber)?.int64Value ?? -1)
        }.prefix(limit)
        let workers = try Workers(asrModel: model, gguf: gguf)
        print("## \(mode) · \(workers.config.asrModelRepo) · \(workers.config.llmGGUFFile)")
        header(["ID", "Archived", "Candidate", "ms", "CER A → B", "MER A → B", "Terms A → B"])
        try await workers.run {
            var completed = 0
            for row in rows {
                let id = (row["id"] as? NSNumber)?.stringValue ?? "?"
                func text(_ key: String) -> String { row[key] as? String ?? "" }
                let dictionary = row["dictionary"] as? [String] ?? []
                let terms = (row["judge"] as? Row)?["terms"] as? [String] ?? []
                var candidate = text("raw_text"), baseline = candidate, elapsed = 0.0
                func skip(_ reason: String) { table([id, "Skipped", reason, "", "", "", ""]) }
                if mode != "asr" {
                    guard text("mode").hasPrefix("clean"), row["pre_snippet_text"] is String,
                          mode != "llm" || !candidate.isEmpty else { skip("No comparable cleanup"); continue }
                    baseline = text("pre_snippet_text")
                }
                if mode != "llm" {
                    let url = URL(fileURLWithPath: text("audio_path"))
                    guard url.resolvingSymlinksInPath().deletingLastPathComponent().path == audio.path,
                          let data = try? Data(contentsOf: url), digest(data) == text("sha256") else {
                        skip("Missing or unverified WAV"); continue
                    }
                    let prompt = Prompts.buildASRHotwordPrompt(
                        terms: dictionary.map { $0.components(separatedBy: " (")[0] }, modelRepo: workers.config.asrModelRepo)
                    let result = try await workers.asr.transcribeWAV(wavBytes: data, prompt: prompt, guessAutoLanguage: true)
                    candidate = result.text
                    elapsed += result.ms
                }
                if mode != "asr" && !candidate.isEmpty {
                    let result = try await workers.llm.cleanup(rawText: candidate, terms: dictionary,
                                                               style: text("style"), context: text("context"))
                    candidate = result.cleanText
                    elapsed += result.totalMS
                }
                func pair(_ score: (String) -> String) -> String { score(baseline) + " → " + score(candidate) }
                let ref = text("silver_expected")
                func compare<T: Equatable>(_ tokenize: (String) -> [T]) -> String {
                    guard mode == "asr", !ref.isEmpty else { return "—" }
                    return pair {
                        var metric = Metrics()
                        metric.add(tokenize(ref), tokenize($0))
                        return metric.rate
                    }
                }
                let hits = terms.isEmpty ? "—" : pair { "\(Metrics.hits(terms, in: $0))/\(terms.count)" }
                table([id, baseline, candidate, number(elapsed), compare(Metrics.chars), compare(Metrics.tokens), hits])
                completed += 1
            }
            print("\nCompared \(completed), skipped \(rows.count - completed)")
        }
    }
}
