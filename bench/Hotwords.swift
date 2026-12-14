import Foundation
import SQLite3
import NaturalLanguage

enum Hotwords {
    /// The realtime server previews without context and prefills a separate final prompt.
    /// On 1.7B an English glossary can influence automatic language detection. Use the
    /// independent preview to pick a language before enabling those terms on release.
    struct LivePrompt: Sendable {
        let automatic: String
        let prefill: String

        func resolve(preview: String) -> (prompt: String, language: String?) {
            guard prefill != automatic, !preview.isEmpty else { return (automatic, nil) }
            // English identifiers can dominate a mixed sentence by character count.
            let nonASCII = preview.filter { !$0.isASCII && $0.isLetter }
            if nonASCII.count >= 2 {
                let language = NLLanguageRecognizer.dominantLanguage(for: nonASCII)
                if language == .simplifiedChinese || language == .traditionalChinese { return (prefill, "zh") }
            } else if nonASCII.isEmpty && NLLanguageRecognizer.dominantLanguage(for: preview) == .english {
                return (prefill, "en")
            }
            return (automatic, nil)
        }
    }

    static func personalTerms() throws -> [String] {
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        guard sqlite3_open_v2(MurmConfig.dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "SELECT term FROM dictionary ORDER BY term COLLATE NOCASE", -1, &statement, nil) == SQLITE_OK
        else { throw BenchError("Cannot read local dictionary") }
        var terms = [String]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return terms
            case SQLITE_ROW: terms.append(String(cString: sqlite3_column_text(statement, 0)))
            default: throw BenchError("Dictionary read failed")
            }
        }
    }

    struct Score {
        var mer = Metrics(), cer = Metrics()
        var hits = 0, total = 0, python = 0, expected = 0, inserted = 0
        var times = [Double](), flags = [String]()

        mutating func add(_ clip: Speech.Clip, _ output: String, _ ms: Double) {
            let ref = clip.spoken
            mer.add(Metrics.tokens(ref), Metrics.tokens(output))
            cer.add(Metrics.chars(ref), Metrics.chars(output))
            hits += Metrics.hits(clip.terms, in: output)
            total += clip.terms.count
            times.append(ms)
            func occurrences(_ text: String) -> Int { text.lowercased().components(separatedBy: "python").count - 1 }
            let want = occurrences(ref), got = occurrences(output)
            expected += want
            python += min(want, got)
            inserted += max(0, got - want)
            func han(_ text: String) -> Int { text.matches(of: #/[\u{4e00}-\u{9fff}]/#).count }
            if output.isEmpty || (han(ref) == 0 ? han(output) > 0 : han(output) * 2 < han(ref)) {
                flags.append(clip.id)
            }
        }
    }

    static func run(_ args: [String]) async throws {
        let live = args.contains("--live"), rates = args.contains("--rates")
        guard args.allSatisfy({ ["--personal", "--live", "--rates"].contains($0) }), !(live && rates) else {
            throw BenchError("Use hotwords [--personal] [--live | --rates]")
        }
        let suite: Speech = try fixture("speech")
        let extra: [Speech.Clip] = try fixture("hotwords")
        let terms = try args.contains("--personal") ? personalTerms() : suite.en_hotwords + ["Python"]
        let words = terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let list = words.prefix(24).joined(separator: "，")
        guard !list.isEmpty else { throw BenchError("Empty glossary") }
        let legacy = words.filter { !$0.allSatisfy(\.isASCII) }.prefix(24)
        let workers = try Workers()
        let automatic = Prompts.buildASRHotwordPrompt(terms: words, modelRepo: workers.config.asrModelRepo)
        let context = "以下是可能出现的专有名词：" + list + "。"
        let guided = LivePrompt(automatic: automatic, prefill: context)
        let baseline = LivePrompt(automatic: automatic, prefill: automatic)
        guard let install = extra.first(where: { $0.id == "install" }) else { throw BenchError("Missing install fixture") }
        let clips: [Speech.Clip]
        let labels: [String], prompts: [String]
        let direct = "常用词：" + list
        if rates {
            clips = [160, 180, 195, 210, 220, 230, 245, 260].map { rate in
                Speech.Clip(id: "install_\(rate)", spoken: install.spoken, voice: install.voice, terms: install.terms, rate: rate)
            }
            labels = ["None", "Python only", "B", "C (zh)"]
            prompts = ["", "常用词：Python", direct, context]
        } else if live {
            clips = extra + suite.clips
            labels = ["A", "E"]
            prompts = [baseline.prefill, guided.prefill]
        } else {
            clips = extra + suite.clips
            labels = ["A", "B", "C", "D"]
            prompts = [automatic, direct, context, direct + "。请按原话转写，保留中英文，不要翻译。"]
        }
        var scores = prompts.map { _ in Score() }
        print("Dictionary \(words.count), selected \(min(24, words.count)), legacy \(legacy.count)")
        try await workers.run {
            let warm = NativeASRSupervisor.pcm16ToWAV(try install.pcm())
            _ = try await workers.asr.transcribeWAV(wavBytes: warm, guessAutoLanguage: true)
            header(["Clip"] + labels)
            for (i, clip) in clips.enumerated() {
                let pcm = try clip.pcm()
                let wav = NativeASRSupervisor.pcm16ToWAV(pcm)
                var cells = labels
                for offset in prompts.indices {
                    let j = (i + offset) % prompts.count
                    let out: String, ms: Double
                    var language = ""
                    if live {
                        let result = try await suite.stream(pcm, workers, hotwords: j == 0 ? baseline : guided)
                        out = result.text
                        ms = result.ms
                        language = " · " + (result.language ?? "auto")
                    } else {
                        let result = try await workers.asr.transcribeWAV(
                            wavBytes: wav, prompt: prompts[j], language: rates && j == 3 ? "zh" : nil, guessAutoLanguage: true)
                        out = result.text
                        ms = result.ms
                    }
                    scores[j].add(clip, out, ms)
                    var m = Metrics()
                    m.add(Metrics.tokens(clip.spoken), Metrics.tokens(out))
                    cells[j] = "\(Metrics.hits(clip.terms, in: out))/\(clip.terms.count) · \(m.rate)" + language
                }
                table([clip.id] + cells)
                fflush(stdout)
            }
        }
        header(["Prompt","Terms","Python","Extra Python","MER","CER","Median ms","Language flags"])
        for (label, s) in zip(labels, scores) {
            table([label, "\(s.hits)/\(s.total)", "\(s.python)/\(s.expected)", "\(s.inserted)", s.mer.rate, s.cer.rate,
                   median(s.times), s.flags.joined(separator: ", ")])
        }
    }
}
