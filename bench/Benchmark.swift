import AVFoundation
import Foundation

struct Speech: Decodable {
    struct Clip: Decodable {
        let id, spoken, voice: String
        let terms: [String]
        let rate: Int

        func pcm() throws -> Data {
            // Prefer the exact historical clip when present so candidates hear identical PCM.
            let cached = URL(fileURLWithPath: "bench/audio/quant/\(id).wav")
            if FileManager.default.fileExists(atPath: cached.path) { return try read(cached) }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            defer { try? FileManager.default.removeItem(at: file) }
            let say = Process()
            say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            say.arguments = ["-v", voice, "-r", String(rate), "--file-format=WAVE", "--data-format=LEI16@16000",
                             "-o", file.path, spoken]
            try say.run()
            say.waitUntilExit()
            guard say.terminationStatus == 0 else { throw BenchError("Cannot synthesize \(voice)") }
            return try read(file)
        }

        private func read(_ file: URL) throws -> Data {
            let audio = try AVAudioFile(forReading: file, commonFormat: .pcmFormatInt16, interleaved: false)
            guard audio.processingFormat.sampleRate == 16000, audio.processingFormat.channelCount == 1,
                  let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: UInt32(audio.length))
            else { throw BenchError("Invalid speech format") }
            try audio.read(into: buffer)
            guard let data = buffer.int16ChannelData, buffer.frameLength > 0 else { throw BenchError("No audio") }
            return Data(bytes: data[0], count: Int(buffer.frameLength) * 2)
        }
    }
    let clips: [Clip]
    let en_hotwords: [String]

    private actor Preview {
        var segments = [Int: String]()
        var first: Double?

        func record(_ id: Int, _ text: String, _ time: Double) {
            if first == nil { first = time }
            segments[id] = text
        }

        var text: String { segments.keys.sorted().compactMap { segments[$0] }.joined() }
    }

    struct Release {
        let first: Double?, short: Bool, ms: Double, text: String, language: String?
    }

    func stream(_ pcm: Data, _ workers: Workers, hotwords: Hotwords.LivePrompt) async throws -> Release {
        let (ws, session) = try await workers.asr.openRealtime(finalPrompt: hotwords.prefill, language: nil)
        let start = Date()
        let preview = Preview()
        let relay = Task {
            while let message = try? await ws.receive() {
                if case .string(let line) = message,
                   let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                   obj["type"] as? String == "transcription.segment", let text = obj["text"] as? String {
                    await preview.record(obj["segment_id"] as? Int ?? 0, text, milliseconds(start))
                }
            }
        }
        defer { relay.cancel(); ws.cancel(with: .normalClosure, reason: nil) }
        for offset in stride(from: 0, to: pcm.count, by: 3200) {
            let end = min(pcm.count, offset + 3200)
            let delay = Double(end) / 32000 - Date().timeIntervalSince(start)
            if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
            try await NativeASRSupervisor.sendPCM16Chunk(ws: ws, pcmBytes: pcm.subdata(in: offset..<end))
        }
        let short = Double(pcm.count) / 32000 <= workers.config.asrShortUtteranceFullDecodeS
        let hint = hotwords.resolve(preview: await preview.text)
        let first = await preview.first
        let release = try await workers.asr.transcribeWAV(wavBytes: NativeASRSupervisor.pcm16ToWAV(pcm),
            prompt: hint.prompt, language: hint.language, realtimeSession: short ? nil : session, guessAutoLanguage: true)
        guard !release.text.isEmpty else { throw BenchError("Missing release transcript") }
        return Release(first: first, short: short, ms: release.ms, text: release.text, language: hint.language)
    }

    func run(_ workers: Workers, count: Int, streaming: Bool) async throws {
        let start = Date()
        _ = try await workers.asr.ensureStarted()
        let ready = milliseconds(start)
        let prompt = Prompts.buildASRHotwordPrompt(terms: en_hotwords, modelRepo: workers.config.asrModelRepo)
        let unfiltered = Prompts.buildASRHotwordPrompt(terms: en_hotwords)
        var cer = Metrics(), mer = Metrics(), wer = Metrics()
        var hits = 0, terms = 0, footprint = 0.0, rss = 0.0
        print("## \(workers.config.asrModelRepo) · ready in \(number(ready)) ms\n")
        header(["Clip", "Terms", "Decode ms", "App prompt", "Unfiltered hotwords", "Preview ms", "Path", "Release ms", "Release text"])
        for (index, clip) in clips.prefix(count).enumerated() {
            let pcm = try clip.pcm()
            let wav = NativeASRSupervisor.pcm16ToWAV(pcm)
            let a = try await workers.asr.transcribeWAV(wavBytes: wav, prompt: prompt, guessAutoLanguage: true)
            let b = try await workers.asr.transcribeWAV(wavBytes: wav, prompt: unfiltered, guessAutoLanguage: true)
            let matched = Metrics.hits(clip.terms, in: a.text)
            hits += matched
            terms += clip.terms.count
            cer.add(Metrics.chars(clip.spoken), Metrics.chars(a.text))
            mer.add(Metrics.tokens(clip.spoken), Metrics.tokens(a.text))
            if clip.voice == "Samantha" { wer.add(Metrics.tokens(clip.spoken), Metrics.tokens(a.text)) }
            var live = ["—","—","—","—"]
            if streaming && [0,1,2,10,11].contains(index) {
                let r = try await stream(pcm, workers, hotwords: .init(automatic: prompt, prefill: prompt))
                guard let first = r.first else { throw BenchError("Missing preview") }
                live = [number(first), r.short ? "full" : "session", number(r.ms), r.text]
            }
            table([clip.id, "\(matched)/\(clip.terms.count)", number(a.ms), a.text, b.text] + live)
            let memory = await workers.asr.status().memory
            footprint = max(footprint, memory.footprint_mb ?? 0)
            rss = max(rss, memory.rss_mb ?? 0)
        }
        print("\nCER \(cer.rate) · MER \(mer.rate) · English WER \(wer.rate) · terms \(hits)/\(terms)")
        print("Largest post-clip footprint / RSS \(number(footprint)) / \(number(rss)) MiB")
    }
}

struct Cleanup: Decodable {
    struct Case: Decodable {
        let id, lang: String
        let raw, style, context, selected, instruction: String?
        let must, must_ci, must_not: [String]?
        let any: [[String]]?
        let min_ratio, max_ratio: Double?

        func check(_ output: String, rawReply: String) -> [String] {
            var fail = [String]()
            if output.isEmpty { fail.append("empty") }
            if rawReply.contains("<think>") || rawReply.contains("</think>") { fail.append("think") }
            for s in must ?? [] where !output.contains(s) { fail.append("missing \(s)") }
            for s in must_ci ?? [] where !output.localizedCaseInsensitiveContains(s) { fail.append("missing \(s)") }
            for s in must_not ?? [] where output.contains(s) { fail.append("forbidden \(s)") }
            for group in any ?? [] where !group.contains(where: { output.contains($0) }) {
                fail.append("missing \(group.joined(separator: "/"))")
            }
            let chinese = output.matches(of: #/[\u{4e00}-\u{9fff}]/#).count
            let english = output.matches(of: #/[a-zA-Z]{2,}/#).count
            if lang == "zh" && Double(chinese) < 0.3 * Double(chinese + english) { fail.append("language") }
            if lang == "en" && chinese > 0 { fail.append("language") }
            let ratio = Double(output.count) / Double(max(1, (raw ?? selected ?? "").count))
            if ratio < (min_ratio ?? 0) || ratio > (max_ratio ?? .infinity) { fail.append("length") }
            return fail
        }
    }
    let clean_cases, command_cases: [Case]
    let glossary: [String]

    func run(_ workers: Workers, count: Int, withASR: Bool) async throws {
        if withASR {
            let speech: Speech = try fixture("speech")
            let wav = NativeASRSupervisor.pcm16ToWAV(try speech.clips[0].pcm())
            _ = try await workers.asr.transcribeWAV(wavBytes: wav, guessAutoLanguage: true)
        }
        let llm = workers.llm
        let start = Date()
        try await llm.ensureStarted()
        let ready = milliseconds(start)
        func clean(_ c: Case, style: String) async throws -> (String, LLMCleanupResult) {
            let messages = Prompts.buildCleanupMessages(rawText: c.raw!, terms: glossary,
                                                       style: style, context: c.context ?? "")
            return try await llm.benchmark(messages, limit: 384)
        }
        let cold = try await clean(clean_cases[1], style: "default").1
        print("## \(workers.config.effectiveLLMDisplayModel) · prompt \(Prompts.snapshot.version.prefix(12))")
        print("\nStartup \(number(ready)) ms · cold prompt \(number(cold.ttftMS)) ms\n")
        await llm.warmPrefix(terms: glossary)
        header(["Case", "Checks", "Prompt ms", "cache_n", "tok/s", "Total ms", "Output"])
        var times = [Double](), rates = [Double]()
        var summaries = [String]()
        for (label, group) in [("Cleanup", clean_cases), ("Command", command_cases)] {
            var passed = 0
            for c in group.prefix(count) {
                let reply: (String, LLMCleanupResult)
                if let style = c.style {
                    reply = try await clean(c, style: style)
                    times.append(reply.1.totalMS)
                } else {
                    let messages = Prompts.buildCommandMessages(selectedText: c.selected!, instruction: c.instruction!, terms: glossary)
                    reply = try await llm.benchmark(messages, limit: 512)
                }
                let r = reply.1
                let errors = c.check(r.cleanText, rawReply: reply.0)
                if errors.isEmpty { passed += 1 }
                rates.append(r.tps)
                table([c.id, errors.isEmpty ? "pass" : errors.joined(separator: ", "), number(r.ttftMS),
                       String(r.cachedPrefixTokens), number(r.tps), number(r.totalMS), r.cleanText])
            }
            summaries.append("\(label) \(passed)/\(min(group.count,count))")
        }
        print("\n" + summaries.joined(separator: " · ") + " · median cleanup \(median(times)) ms · \(median(rates)) tok/s")
        if count >= 6 {
            await llm.warmPrefix(terms: glossary)
            var hot = [Double](), cache = [Double](), switches = [Double]()
            for c in clean_cases.filter({ $0.style == "default" }).prefix(6) {
                let r = try await clean(c, style: "default").1
                hot.append(r.ttftMS)
                cache.append(Double(r.cachedPrefixTokens))
            }
            for style in ["chat","default","email","default","code","default"] {
                switches.append(try await clean(clean_cases[0], style: style).1.ttftMS)
            }
            print("Hot prompt \(median(hot)) ms · cache_n \(median(cache)) · hits \(cache.filter { $0 > 64 }.count)/\(cache.count) · style switch \(median(switches)) ms")
        }
        let mem = await llm.status().memory
        print("LLM footprint / RSS \(number(mem.footprint_mb ?? 0)) / \(number(mem.rss_mb ?? 0)) MiB")
        if withASR { print("ASR footprint \(number(await workers.asr.status().memory.footprint_mb ?? 0)) MiB") }
    }
}
