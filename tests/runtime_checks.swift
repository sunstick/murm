import Foundation
import os
import SQLite3

private final class RenameBarrier: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private struct State {
        var entered = false
        var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        var released = false
        var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    }

    func enterAndWait() async {
        await withCheckedContinuation { cont in
            let shouldWait = lock.withLock { state -> Bool in
                state.entered = true
                let waiters = state.enteredWaiters
                state.enteredWaiters.removeAll()
                waiters.forEach { $0.resume() }
                if state.released { return false }
                state.releaseWaiters.append(cont)
                return true
            }
            if !shouldWait {
                cont.resume()
            }
        }
    }

    func waitUntilEntered() async {
        let already = lock.withLock { $0.entered }
        if already { return }
        await withCheckedContinuation { cont in
            let shouldWait = lock.withLock { state -> Bool in
                if state.entered { return false }
                state.enteredWaiters.append(cont)
                return true
            }
            if !shouldWait {
                cont.resume()
            }
        }
    }

    func release() {
        let waiters = lock.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.released = true
            let w = state.releaseWaiters
            state.releaseWaiters.removeAll()
            return w
        }
        waiters.forEach { $0.resume() }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<T>
    init(_ initial: T) { self.lock = OSAllocatedUnfairLock(initialState: initial) }
    func withLock<R: Sendable>(_ body: @Sendable (inout T) -> R) -> R { lock.withLock(body) }
}

private final class GateQueueSignal: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private struct State {
        var totalQueued = 0
        var waiters: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
    }

    func noteQueued() {
        let ready = lock.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.totalQueued += 1
            var done: [CheckedContinuation<Void, Never>] = []
            state.waiters.removeAll { waiter in
                if state.totalQueued >= waiter.target {
                    done.append(waiter.cont)
                    return true
                }
                return false
            }
            return done
        }
        ready.forEach { $0.resume() }
    }

    func waitUntilQueued(count: Int) async {
        await withCheckedContinuation { cont in
            let immediate = lock.withLock { state -> Bool in
                if state.totalQueued >= count { return true }
                state.waiters.append((count, cont))
                return false
            }
            if immediate {
                cont.resume()
            }
        }
    }
}

private struct SimulatedCommitError: Error {}

@main
enum RuntimeChecks {
    static func main() async throws {
        let terms = ["MLX", "Murm", "飞书"]
        let prompt = Prompts.buildASRHotwordPrompt(terms: terms, modelRepo: MurmConfig().asrModelRepo)
        precondition(prompt.contains("飞书") && !prompt.contains("MLX"))
        let plainSection = Prompts.formatGlossarySection(terms: ["MLX", "Murm"])
        precondition(plainSection.contains("MLX, Murm") && !plainSection.contains("带备注词条"))
        let notedSection = Prompts.formatGlossarySection(terms: ["MLX", "Qwen (大模型；常误听 coin)"])
        precondition(notedSection.contains("MLX, Qwen") && notedSection.contains("- Qwen：大模型；常误听 coin"))
        let defaults = MurmConfig()
        precondition(defaults.defaultMode == "raw")
        precondition(LLMModelOption.matching(file: defaults.llmGGUFFile) == .gemma4E4B)
        precondition(LLMModelOption.matching(file: "/tmp/Qwen3-4B-Instruct-2507-Q4_K_M.gguf") == .qwen3_4B)
        precondition(LLMModelOption.matching(file: "custom.gguf") == nil)
        let snippets = [SnippetEntry(trigger: "我的邮箱", expansion: "test@example.com")]
        precondition(Prompts.applySnippets("我的邮箱。", snippets: snippets) == "test@example.com")
        precondition(Prompts.applySnippets("请发到我的邮箱谢谢", snippets: snippets) == "请发到test@example.com谢谢")
        let first = "今天有三件事要做。第一，测一下 0.6B 和 1.7B 模型。"
        let pipeline = ClausePipeline(cleanupFn: {
            LLMCleanupResult(cleanText: $0, totalMS: 10, ttftMS: 1, tps: 40,
                             cachedPrefixTokens: 100, prefixCacheHit: true)
        }, minClauseChars: 4)
        let n = await pipeline.onPreview(first + "第二，接上后处理", segmentIsFinal: true)
        precondition(n == 2)
        let result = try await pipeline.finalize(first + "第二，接上后处理。")
        precondition(result.timings["reused_clauses"] as? Int == 2 && result.cleanText.contains("第二"))

        // A corrected final transcript must take precedence over stale preview cleanup.
        for (preview, final, reuse) in [
            ("我们明天下午三点在会议室见。", "我们明天下午四点在会议室见。", 0),
            ("我确认这个版本可以上线了。", "我确认这个版本不可以上线了。", 0),
            ("请把金额改成 15 元然后保存。", "请把金额改成 1.5 元然后保存。", 0),
            ("请把版本更新到 1.25 然后重启。", "请把版本更新到 1.26 然后重启。", 0),
            ("Please send this email to Alice today.", "Please send this email to Alex today.", 0),
            ("这次发布请保留参数 --watch。", "这次发布请保留参数 watch。", 0),
            ("我们明天下午三点在会议室见。", "我们明天下午三点在会议室见。不对，是四点。", 0),
            ("我们这周决定在周五发布新版本。", "我们这周决定在周五发布新版本。", 1),
            ("今天晚上六点要去机场接人。", "今天晚上六点要去机场接人。下一步再订机票。", 1),
            ("第一件事先确认版本信息。第二件事联系小王安排上线。",
             "第一件事先确认版本信息。 第二件事联系小李安排上线。", 1),
        ] {
            let trial = ClausePipeline(cleanupFn: {
                LLMCleanupResult(cleanText: $0, totalMS: 0, ttftMS: 0, tps: 0,
                                 cachedPrefixTokens: 0, prefixCacheHit: false)
            })
            let locked = await trial.onPreview(preview, segmentIsFinal: true)
            precondition(locked > 0)
            let output = try await trial.finalize(final)
            precondition(output.timings["reused_clauses"] as? Int == reuse)
            precondition(output.cleanText == final.replacingOccurrences(of: "。 ", with: "。"))
        }
        var mer = Metrics()
        mer.add(Metrics.tokens("明天四点 MLX C++"), Metrics.tokens("明天4点 MLX C++"))
        precondition(mer.errors == 0 && mer.length == 6)
        precondition(Metrics.hits(["GitHub Actions"], in: "github-actions") == 1)

        // Long recording: timestamp formatting, silence tracker, chunking, StreamingWAVWriter, SQLite + Markdown store
        precondition(TranscriptSegment.formatTimestamp(0) == "00:00")
        precondition(TranscriptSegment.formatTimestamp(75) == "01:15")
        precondition(TranscriptSegment.formatTimestamp(3661) == "1:01:01")

        var tracker = SilenceTracker(timeoutSeconds: 0.3)
        let silentPCM = Data(repeating: 0, count: 3200) // 100ms silence
        var loudSamples = [Int16](repeating: 4000, count: 1600)
        let loudPCM = Data(bytes: &loudSamples, count: loudSamples.count * 2)
        precondition(!tracker.observe(pcm16: silentPCM))
        precondition(!tracker.observe(pcm16: silentPCM))
        precondition(tracker.warningRemainingSeconds() == 1)
        precondition(!tracker.observe(pcm16: loudPCM))
        precondition(tracker.silentSeconds == 0)
        precondition(!tracker.observe(pcm16: silentPCM))
        precondition(!tracker.observe(pcm16: silentPCM))
        tracker.noteSpeechActivity()
        precondition(tracker.silentSeconds == 0)
        precondition(!tracker.observe(pcm16: silentPCM))
        precondition(!tracker.observe(pcm16: silentPCM))
        precondition(tracker.observe(pcm16: silentPCM)) // 0.3s reached -> triggers auto-stop
        var offTracker = SilenceTracker(timeoutSeconds: 0)
        for _ in 0..<10 { precondition(!offTracker.observe(pcm16: silentPCM)) }
        precondition(offTracker.warningRemainingSeconds() == nil)

        let segs = [
            TranscriptSegment(id: 0, startS: 0, endS: 25, text: String(repeating: "测试段落一。", count: 20)),
            TranscriptSegment(id: 1, startS: 25, endS: 50, text: String(repeating: "测试段落二。", count: 20)),
            TranscriptSegment(id: 2, startS: 50, endS: 75, text: String(repeating: "测试段落三。", count: 20)),
        ]
        let chunks = Prompts.chunkLongText(segments: segs, rawText: "", maxChars: 150)
        precondition(chunks.count == 3 && chunks.allSatisfy { $0.count <= 150 })

        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("murm-long-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)

        let wavURL = tmpRoot.appendingPathComponent("stream.wav")
        let writer = try StreamingWAVWriter(url: wavURL, sampleRate: 16_000, channels: 1, headerSyncIntervalBytes: 4000)
        let pcmChunk = Data(repeating: 0x12, count: 3200) // 100ms
        for _ in 0..<5 {
            writer.append(pcmChunk)
        }
        writer.close()
        let wavData = try Data(contentsOf: wavURL)
        precondition(wavData.count == 44 + 16_000)
        precondition(String(data: wavData.subdata(in: 0..<4), encoding: .utf8) == "RIFF")
        let riffSize = wavData.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let dataSize = wavData.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        precondition(riffSize == 36 + 16_000 && dataSize == 16_000)
        precondition(writer.durationSeconds == 0.5)

        let store = MurmStore(dbURL: tmpRoot.appendingPathComponent("murm.db"))
        let (_, audioURL, mdURL) = try store.prepareLongSessionDirectory(sessionID: "2026-12-17_10-00-00_abcd")
        try wavData.write(to: audioURL)
        let rec = LongRecordingRecord(
            id: "2026-12-17_10-00-00_abcd",
            title: "Architecture Sync",
            createdAt: 1_797_500_000,
            updatedAt: 1_797_500_050,
            durationS: 50,
            status: "completed",
            audioPath: audioURL.path,
            markdownPath: mdURL.path,
            segments: [
                TranscriptSegment(id: 0, startS: 0, endS: 25, text: "First segment about Murm."),
                TranscriptSegment(id: 1, startS: 25, endS: 50, text: "Second segment about MLX."),
            ],
            rawText: "First segment about Murm.\nSecond segment about MLX.",
            cleanText: nil,
            asrModel: "mlx-community/Qwen3-ASR-1.7B-6bit",
            llmModel: nil
        )
        let saved = await store.upsertLongSessionAsync(rec)
        precondition(saved)
        let listed = await store.listLongSessionsAsync()
        precondition(
            listed.count == 1
                && listed[0].title == "Architecture Sync"
                && listed[0].segments.count == 2
                && listed[0].asrModel == "mlx-community/Qwen3-ASR-1.7B-6bit"
                && listed[0].cleanText == nil
                && listed[0].llmModel == nil
        )
        let fetchedBefore = store.getLongSession(id: rec.id)
        precondition(
            fetchedBefore?.asrModel == "mlx-community/Qwen3-ASR-1.7B-6bit"
                && fetchedBefore?.cleanText == nil
                && fetchedBefore?.llmModel == nil
        )
        let updated = await store.updateLongSessionPostProcessAsync(
            id: rec.id,
            cleanText: "Cleaned text here.",
            llmModel: "gemma-4-E4B"
        )
        precondition(
            updated?.cleanText == "Cleaned text here."
                && updated?.asrModel == "mlx-community/Qwen3-ASR-1.7B-6bit"
                && updated?.llmModel == "gemma-4-E4B"
        )
        let listedAfter = await store.listLongSessionsAsync()
        precondition(
            listedAfter.count == 1
                && listedAfter[0].cleanText == "Cleaned text here."
                && listedAfter[0].asrModel == "mlx-community/Qwen3-ASR-1.7B-6bit"
                && listedAfter[0].llmModel == "gemma-4-E4B"
        )
        let fetchedAfter = store.getLongSession(id: rec.id)
        precondition(
            fetchedAfter?.cleanText == "Cleaned text here."
                && fetchedAfter?.asrModel == "mlx-community/Qwen3-ASR-1.7B-6bit"
                && fetchedAfter?.llmModel == "gemma-4-E4B"
        )
        let mdContent = try String(contentsOf: mdURL, encoding: .utf8)
        precondition(mdContent.contains("# Architecture Sync"))
        precondition(!mdContent.contains("## Summary"))
        precondition(mdContent.contains("## Cleaned Transcript"))
        precondition(mdContent.contains("[00:00 - 00:25]"))
        let renamed = await store.renameLongSessionAsync(id: rec.id, title: "Updated Title")
        precondition(renamed?.title == "Updated Title")

        // Combine sessions chronologically (audio WAV + offset timestamps)
        let (_, audioURL2, mdURL2) = try store.prepareLongSessionDirectory(sessionID: "2026-12-17_09-00-00_early")
        try wavData.write(to: audioURL2)
        let earlier = LongRecordingRecord(
            id: "2026-12-17_09-00-00_early",
            title: "Earlier Part",
            createdAt: 1_797_496_400, // 1 hour earlier than `rec`
            updatedAt: 1_797_496_430,
            durationS: 30,
            status: "completed",
            audioPath: audioURL2.path,
            markdownPath: mdURL2.path,
            segments: [
                TranscriptSegment(id: 0, startS: 0, endS: 30, text: "Intro before main sync."),
            ],
            rawText: "Intro before main sync.",
            cleanText: nil,
            asrModel: "mlx-community/Qwen3-ASR-1.7B-6bit",
            llmModel: nil
        )
        await store.upsertLongSessionAsync(earlier)
        // Pass IDs in reverse order to verify chronological sorting (earlier first, then rec)
        let combined = try await LongSessionCombiner.combine(
            store: store,
            ids: [rec.id, earlier.id],
            title: "Full Combined Sync",
            deleteOriginals: false
        )
        precondition(combined.title == "Full Combined Sync")
        precondition(combined.segments.count == 3)
        precondition(combined.segments[0].text == "Intro before main sync.")
        precondition(combined.segments[1].text == "First segment about Murm." && combined.segments[1].startS == 30)
        precondition(combined.segments[2].text == "Second segment about MLX." && combined.segments[2].endS == 80)
        precondition(combined.durationS == 80)
        let combinedWav = try Data(contentsOf: URL(fileURLWithPath: combined.audioPath))
        precondition(combinedWav.count == 44 + 32_000) // two 16,000-byte PCM clips merged

        // Regression #1: ASR reconnect stalling for 7s must NOT drop disk audio on Stop or Pause+Resume
        let asrStub = NativeASRSupervisor(config: MurmConfig(), modelStore: HFModelStore())
        do {
            let slowID = "2026-12-19_23-30-00_slowstop"
            let (_, slowAudioURL, slowMDURL) = try store.prepareLongSessionDirectory(sessionID: slowID)
            let slowWriter = try StreamingWAVWriter(url: slowAudioURL, sampleRate: 16_000, channels: 1, headerSyncIntervalBytes: 6400)
            let slowRecord = LongRecordingRecord(
                id: slowID, title: "Slow Reconnect Stop", createdAt: 1_797_600_000, updatedAt: 1_797_600_000,
                durationS: 0, status: "recording", audioPath: slowAudioURL.path, markdownPath: slowMDURL.path,
                segments: [], rawText: "", cleanText: nil, asrModel: "test", llmModel: nil
            )
            let slowSession = LongRecordingSession(
                config: MurmConfig(), store: store, asr: asrStub, record: slowRecord, wavWriter: slowWriter, ws: nil,
                onUpdate: { _ in },
                openRealtimeFn: {
                    try await Task.sleep(nanoseconds: 7_000_000_000)
                    throw URLError(.cannotConnectToHost)
                }
            )
            let (s1, c1) = AsyncStream<Data>.makeStream()
            await slowSession.start(pcmStream: s1)
            var expectedPayload1 = Data()
            for idx in 1...10 {
                let chunk = Data(repeating: UInt8(idx), count: 3200)
                expectedPayload1.append(chunk)
                c1.yield(chunk)
            }
            c1.finish()
            let tFinishStart = CFAbsoluteTimeGetCurrent()
            let finished1 = await slowSession.finish()
            let finishElapsed = CFAbsoluteTimeGetCurrent() - tFinishStart
            let wav1 = try Data(contentsOf: slowAudioURL)
            let wav1DataSize = wav1.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
            precondition(finished1.status == "completed" && finished1.durationS == 1.0)
            precondition(wav1.count == 44 + 32_000 && wav1DataSize == 32_000)
            precondition(wav1.subdata(in: 44..<wav1.count) == expectedPayload1) // exact byte order preserved
            precondition(finishElapsed < 5.5) // bounded below 7s stalled reconnect
            precondition(store.getLongSession(id: slowID)?.status == "completed")
            precondition(FileManager.default.fileExists(atPath: slowMDURL.path))
            _ = await store.deleteLongSessionAsync(id: slowID)

            // Pause while chunks are in-flight during slow reconnect, then finish directly without resuming
            let pauseID = "2026-12-19_23-31-00_slowpause"
            let (_, pauseAudioURL, pauseMDURL) = try store.prepareLongSessionDirectory(sessionID: pauseID)
            let pauseWriter = try StreamingWAVWriter(url: pauseAudioURL, sampleRate: 16_000, channels: 1)
            let pauseRecord = LongRecordingRecord(
                id: pauseID, title: "Slow Reconnect Pause", createdAt: 1_797_600_100, updatedAt: 1_797_600_100,
                durationS: 0, status: "recording", audioPath: pauseAudioURL.path, markdownPath: pauseMDURL.path,
                segments: [], rawText: "", cleanText: nil, asrModel: "test", llmModel: nil
            )
            let pauseSession = LongRecordingSession(
                config: MurmConfig(), store: store, asr: asrStub, record: pauseRecord, wavWriter: pauseWriter, ws: nil,
                onUpdate: { _ in },
                openRealtimeFn: {
                    try await Task.sleep(nanoseconds: 7_000_000_000)
                    throw URLError(.cannotConnectToHost)
                }
            )
            let (s2, c2) = AsyncStream<Data>.makeStream()
            await pauseSession.start(pcmStream: s2)
            for _ in 0..<5 { c2.yield(pcmChunk) } // 0.5s before pause
            await pauseSession.pause()
            // Even while paused, yielding a pre-pause tail chunk must NOT be dropped by disk writer
            c2.yield(pcmChunk) // +0.1s tail arriving right as pause begins
            try await Task.sleep(nanoseconds: 50_000_000)
            await pauseSession.resume()
            for _ in 0..<4 { c2.yield(pcmChunk) } // +0.4s after resume -> total 1.0s
            c2.finish()
            let finished2 = await pauseSession.finish()
            let wav2 = try Data(contentsOf: pauseAudioURL)
            precondition(finished2.status == "completed" && finished2.durationS == 1.0 && wav2.count == 44 + 32_000)
            _ = await store.deleteLongSessionAsync(id: pauseID)
        }

        // Regression #2: Mismatched WAV sample rates & truncated WAVs must fail combine & leave zero orphans
        do {
            let id48 = "2026-12-19_23-32-00_48khz"
            let (_, audio48URL, md48URL) = try store.prepareLongSessionDirectory(sessionID: id48)
            let writer48 = try StreamingWAVWriter(url: audio48URL, sampleRate: 48_000, channels: 1)
            writer48.append(Data(repeating: 0x34, count: 96_000))
            writer48.close()
            let rec48 = LongRecordingRecord(
                id: id48, title: "48kHz Clip", createdAt: 1_797_600_200, updatedAt: 1_797_600_201,
                durationS: 1.0, status: "completed", audioPath: audio48URL.path, markdownPath: md48URL.path,
                segments: [TranscriptSegment(id: 0, startS: 0, endS: 1.0, text: "48k clip")],
                rawText: "48k clip", cleanText: nil, asrModel: "test", llmModel: nil
            )
            _ = await store.upsertLongSessionAsync(rec48)
            let beforeFolders = Set(((try? FileManager.default.contentsOfDirectory(atPath: store.transcriptsRootURL.path)) ?? []))
            var mismatchThrew = false
            do {
                _ = try await LongSessionCombiner.combine(
                    store: store,
                    ids: [earlier.id, id48],
                    title: "Should Fail",
                    deleteOriginals: true
                )
            } catch {
                mismatchThrew = true
            }
            precondition(mismatchThrew)
            precondition(store.getLongSession(id: earlier.id) != nil && store.getLongSession(id: id48) != nil)
            precondition(FileManager.default.fileExists(atPath: earlier.audioPath))
            precondition(FileManager.default.fileExists(atPath: earlier.markdownPath))
            precondition(FileManager.default.fileExists(atPath: audio48URL.path))
            let afterFolders = Set(((try? FileManager.default.contentsOfDirectory(atPath: store.transcriptsRootURL.path)) ?? []))
            precondition(afterFolders == beforeFolders) // no orphan *_combined_* directory left behind
            _ = await store.deleteLongSessionAsync(id: id48)

            // Truncated WAV (header claims 16,000 bytes, file only has 8,000 PCM bytes) must fail safely
            let truncID = "2026-12-19_23-32-30_trunc"
            let (_, truncAudioURL, truncMDURL) = try store.prepareLongSessionDirectory(sessionID: truncID)
            var truncData = StreamingWAVWriter.makeHeader(pcmByteCount: 16_000, sampleRate: 16_000, channels: 1)
            truncData.append(Data(repeating: 0x55, count: 8_000))
            try truncData.write(to: truncAudioURL)
            let truncRec = LongRecordingRecord(
                id: truncID, title: "Truncated", createdAt: 1_797_600_250, updatedAt: 1_797_600_251,
                durationS: 0.5, status: "interrupted", audioPath: truncAudioURL.path, markdownPath: truncMDURL.path,
                segments: [], rawText: "trunc", cleanText: nil, asrModel: "test", llmModel: nil
            )
            _ = await store.upsertLongSessionAsync(truncRec)
            var truncThrew = false
            do {
                _ = try await LongSessionCombiner.combine(store: store, ids: [earlier.id, truncID], deleteOriginals: true)
            } catch {
                truncThrew = true
            }
            precondition(truncThrew && store.getLongSession(id: truncID) != nil)
            _ = await store.deleteLongSessionAsync(id: truncID)
        }

        // Regression #3: SQLite INSERT failure, DELETE failure inside combine transaction (rollback!), & standalone DELETE failure
        do {
            let dbPath = tmpRoot.appendingPathComponent("murm.db").path
            var rawDB: OpaquePointer?
            precondition(sqlite3_open(dbPath, &rawDB) == SQLITE_OK && rawDB != nil)
            defer { sqlite3_close(rawDB) }
            let foldersBefore = Set(((try? FileManager.default.contentsOfDirectory(atPath: store.transcriptsRootURL.path)) ?? []))

            // 3a. Combined INSERT fails -> originals untouched, combined folder cleaned up
            precondition(sqlite3_exec(rawDB, """
                CREATE TRIGGER fail_combined_insert BEFORE INSERT ON long_sessions
                WHEN NEW.id LIKE '%_combined_%'
                BEGIN SELECT RAISE(ABORT, 'simulated insert failure'); END;
                """, nil, nil, nil) == SQLITE_OK)
            var insertThrew = false
            do {
                _ = try await LongSessionCombiner.combine(store: store, ids: [earlier.id, rec.id], title: "Should Abort", deleteOriginals: true)
            } catch {
                insertThrew = true
            }
            precondition(insertThrew)
            precondition(store.getLongSession(id: earlier.id) != nil && store.getLongSession(id: rec.id) != nil)
            precondition(FileManager.default.fileExists(atPath: earlier.audioPath))
            precondition(FileManager.default.fileExists(atPath: earlier.markdownPath))
            precondition(FileManager.default.fileExists(atPath: rec.audioPath))
            precondition(Set(((try? FileManager.default.contentsOfDirectory(atPath: store.transcriptsRootURL.path)) ?? [])) == foldersBefore)
            precondition(sqlite3_exec(rawDB, "DROP TRIGGER fail_combined_insert;", nil, nil, nil) == SQLITE_OK)

            // 3b. Combined INSERT succeeds, second DELETE fails -> ENTIRE transaction rolls back, no combined row/folder, both originals intact
            precondition(sqlite3_exec(rawDB, """
                CREATE TRIGGER fail_second_delete BEFORE DELETE ON long_sessions
                WHEN OLD.id = '\(rec.id)'
                BEGIN SELECT RAISE(ABORT, 'simulated mid-transaction delete failure'); END;
                """, nil, nil, nil) == SQLITE_OK)
            var midTxThrew = false
            do {
                _ = try await LongSessionCombiner.combine(store: store, ids: [earlier.id, rec.id], title: "Should Rollback", deleteOriginals: true)
            } catch {
                midTxThrew = true
            }
            precondition(midTxThrew)
            precondition(store.getLongSession(id: earlier.id) != nil && store.getLongSession(id: rec.id) != nil)
            precondition(store.listLongSessions().allSatisfy { $0.title != "Should Rollback" })
            precondition(FileManager.default.fileExists(atPath: earlier.audioPath))
            precondition(FileManager.default.fileExists(atPath: rec.audioPath))
            precondition(Set(((try? FileManager.default.contentsOfDirectory(atPath: store.transcriptsRootURL.path)) ?? [])) == foldersBefore)
            precondition(sqlite3_exec(rawDB, "DROP TRIGGER fail_second_delete;", nil, nil, nil) == SQLITE_OK)

            // 3c. Standalone DELETE fails -> returns false and leaves files on disk intact
            precondition(sqlite3_exec(rawDB, """
                CREATE TRIGGER fail_session_delete BEFORE DELETE ON long_sessions
                BEGIN SELECT RAISE(ABORT, 'simulated delete failure'); END;
                """, nil, nil, nil) == SQLITE_OK)
            let deleteResult = await store.deleteLongSessionAsync(id: earlier.id)
            precondition(!deleteResult)
            precondition(store.getLongSession(id: earlier.id) != nil)
            precondition(FileManager.default.fileExists(atPath: earlier.audioPath))
            precondition(FileManager.default.fileExists(atPath: earlier.markdownPath))
            precondition(sqlite3_exec(rawDB, "DROP TRIGGER fail_session_delete;", nil, nil, nil) == SQLITE_OK)
        }

        let deletedCombined = await store.deleteLongSessionAsync(id: combined.id)
        let deletedEarlier = await store.deleteLongSessionAsync(id: earlier.id)
        let deleted = await store.deleteLongSessionAsync(id: rec.id)
        precondition(deletedCombined && deletedEarlier && deleted && !FileManager.default.fileExists(atPath: mdURL.path))

        // Legacy v0.5.0 schema backward-compatibility check (summary_text column still present)
        do {
            let legacyRoot = tmpRoot.appendingPathComponent("legacy", isDirectory: true)
            let legacyID = "2026-12-16_08-00-00_legacy"
            let legacyFolder = legacyRoot.appendingPathComponent("transcripts/\(legacyID)", isDirectory: true)
            try FileManager.default.createDirectory(at: legacyFolder, withIntermediateDirectories: true)
            let legacyAudioURL = legacyFolder.appendingPathComponent("audio.wav")
            let legacyMDURL = legacyFolder.appendingPathComponent("transcript.md")
            try wavData.write(to: legacyAudioURL)
            let legacyInitialMD = """
            # Legacy Session

            ## Summary

            Legacy summary content

            ## Transcript

            Legacy raw text.
            """
            try legacyInitialMD.write(to: legacyMDURL, atomically: true, encoding: .utf8)

            let legacyDBURL = legacyRoot.appendingPathComponent("legacy.db")
            var legacyRawDB: OpaquePointer?
            precondition(sqlite3_open(legacyDBURL.path, &legacyRawDB) == SQLITE_OK && legacyRawDB != nil)
            defer { sqlite3_close(legacyRawDB) }
            let legacyDDL = """
            CREATE TABLE long_sessions (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                duration_s REAL NOT NULL DEFAULT 0,
                status TEXT NOT NULL DEFAULT 'recording',
                audio_path TEXT NOT NULL,
                markdown_path TEXT NOT NULL,
                segments_json TEXT NOT NULL DEFAULT '[]',
                raw_text TEXT NOT NULL DEFAULT '',
                clean_text TEXT,
                summary_text TEXT,
                asr_model TEXT NOT NULL DEFAULT '',
                llm_model TEXT
            );
            """
            precondition(sqlite3_exec(legacyRawDB, legacyDDL, nil, nil, nil) == SQLITE_OK)
            let insertSQL = """
            INSERT INTO long_sessions (
                id, title, created_at, updated_at, duration_s, status,
                audio_path, markdown_path, segments_json, raw_text,
                clean_text, summary_text, asr_model, llm_model
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, NULL)
            """
            var insStmt: OpaquePointer?
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            precondition(sqlite3_prepare_v2(legacyRawDB, insertSQL, -1, &insStmt, nil) == SQLITE_OK && insStmt != nil)
            sqlite3_bind_text(insStmt, 1, legacyID, -1, transient)
            sqlite3_bind_text(insStmt, 2, "Legacy Session", -1, transient)
            sqlite3_bind_double(insStmt, 3, 1_797_400_000)
            sqlite3_bind_double(insStmt, 4, 1_797_400_010)
            sqlite3_bind_double(insStmt, 5, 10)
            sqlite3_bind_text(insStmt, 6, "completed", -1, transient)
            sqlite3_bind_text(insStmt, 7, legacyAudioURL.path, -1, transient)
            sqlite3_bind_text(insStmt, 8, legacyMDURL.path, -1, transient)
            sqlite3_bind_text(insStmt, 9, "[]", -1, transient)
            sqlite3_bind_text(insStmt, 10, "Legacy raw text.", -1, transient)
            sqlite3_bind_text(insStmt, 11, "Legacy summary content", -1, transient)
            sqlite3_bind_text(insStmt, 12, "legacy-asr", -1, transient)
            precondition(sqlite3_step(insStmt) == SQLITE_DONE)
            sqlite3_finalize(insStmt)

            // 1. Opening and reading legacy DB decodes cleanly and leaves pre-existing transcript.md untouched
            let legacyStore = MurmStore(dbURL: legacyDBURL)
            let legacyListed = await legacyStore.listLongSessionsAsync()
            precondition(
                legacyListed.count == 1
                    && legacyListed[0].id == legacyID
                    && legacyListed[0].asrModel == "legacy-asr"
                    && legacyListed[0].llmModel == nil
            )
            let legacyFetched = legacyStore.getLongSession(id: legacyID)
            precondition(legacyFetched?.asrModel == "legacy-asr" && legacyFetched?.llmModel == nil)
            let mdBeforeUpdate = try String(contentsOf: legacyMDURL, encoding: .utf8)
            precondition(mdBeforeUpdate.contains("## Summary"))

            // 2. Updating post-process and renaming succeed and persist cleanly
            let legacyUpdated = await legacyStore.updateLongSessionPostProcessAsync(
                id: legacyID,
                cleanText: "Legacy cleaned.",
                llmModel: "legacy-llm"
            )
            precondition(legacyUpdated != nil)
            let legacyRenamed = await legacyStore.renameLongSessionAsync(id: legacyID, title: "Legacy Renamed")
            precondition(legacyRenamed != nil)
            let legacyListedAfter = await legacyStore.listLongSessionsAsync()
            let legacyMatch = legacyListedAfter.first(where: { $0.id == legacyID })
            precondition(
                legacyMatch?.title == "Legacy Renamed"
                    && legacyMatch?.cleanText == "Legacy cleaned."
                    && legacyMatch?.asrModel == "legacy-asr"
                    && legacyMatch?.llmModel == "legacy-llm"
            )
            let legacyFetchedAfter = legacyStore.getLongSession(id: legacyID)
            precondition(
                legacyFetchedAfter?.title == "Legacy Renamed"
                    && legacyFetchedAfter?.cleanText == "Legacy cleaned."
                    && legacyFetchedAfter?.asrModel == "legacy-asr"
                    && legacyFetchedAfter?.llmModel == "legacy-llm"
            )

            // 3. Inserting a new session into the legacy DB succeeds with NULL llm_model
            let secondID = "2026-12-16_09-00-00_second"
            let (_, secondAudioURL, secondMDURL) = try legacyStore.prepareLongSessionDirectory(sessionID: secondID)
            try wavData.write(to: secondAudioURL)
            let secondRec = LongRecordingRecord(
                id: secondID,
                title: "Second New Session",
                createdAt: 1_797_403_600,
                updatedAt: 1_797_403_610,
                durationS: 10,
                status: "completed",
                audioPath: secondAudioURL.path,
                markdownPath: secondMDURL.path,
                segments: [],
                rawText: "New raw text.",
                cleanText: nil,
                asrModel: "new-asr",
                llmModel: nil
            )
            let secondSaved = await legacyStore.upsertLongSessionAsync(secondRec)
            precondition(secondSaved)
            let secondListed = await legacyStore.listLongSessionsAsync().first(where: { $0.id == secondID })
            let secondFetched = legacyStore.getLongSession(id: secondID)
            precondition(secondListed?.asrModel == "new-asr" && secondListed?.llmModel == nil)
            precondition(secondFetched?.asrModel == "new-asr" && secondFetched?.llmModel == nil)

            // 4. Raw SQLite confirms legacy summary_text survived untouched and new row has SQLITE_NULL
            var qStmt: OpaquePointer?
            let querySQL = "SELECT summary_text FROM long_sessions WHERE id = ?"
            precondition(sqlite3_prepare_v2(legacyRawDB, querySQL, -1, &qStmt, nil) == SQLITE_OK && qStmt != nil)
            defer { sqlite3_finalize(qStmt) }
            sqlite3_bind_text(qStmt, 1, legacyID, -1, transient)
            precondition(sqlite3_step(qStmt) == SQLITE_ROW)
            precondition(sqlite3_column_type(qStmt, 0) == SQLITE_TEXT)
            let survivingSummary = String(cString: sqlite3_column_text(qStmt, 0))
            precondition(survivingSummary == "Legacy summary content")

            sqlite3_reset(qStmt)
            sqlite3_clear_bindings(qStmt)
            sqlite3_bind_text(qStmt, 1, secondID, -1, transient)
            precondition(sqlite3_step(qStmt) == SQLITE_ROW)
            precondition(sqlite3_column_type(qStmt, 0) == SQLITE_NULL)

            // 5. Rewritten transcript.md reflects new title/cleaned text and omits ## Summary
            let mdAfterUpdate = try String(contentsOf: legacyMDURL, encoding: .utf8)
            precondition(mdAfterUpdate.contains("# Legacy Renamed"))
            precondition(mdAfterUpdate.contains("## Cleaned Transcript"))
            precondition(!mdAfterUpdate.contains("## Summary"))
        }

        // MARK: - Long Recording Rename Backend, Normalization, Transactions, Actor & State Machines

        // 1. Title scalar sanitization & normalization
        precondition(LongRecordingRecord.normalizedTitle("") == nil)
        precondition(LongRecordingRecord.normalizedTitle("   \t\r\n  ") == nil)
        precondition(LongRecordingRecord.normalizedTitle("\u{0000}\u{001B}\u{007F}\u{0080}\u{009F}") == nil)
        precondition(LongRecordingRecord.normalizedTitle("\u{000B}\u{000C}\u{0085}\u{2028}\u{2029}") == nil)
        precondition(LongRecordingRecord.sanitizeTitleScalars("  Hello\r\n\t  World  ") == "Hello World")
        precondition(LongRecordingRecord.sanitizeTitleScalars("A\u{0000}B") == "AB")
        precondition(LongRecordingRecord.sanitizeTitleScalars("A\u{001B}B") == "AB")
        precondition(LongRecordingRecord.sanitizeTitleScalars("A\u{007F}B\u{0085}C\u{0090}D") == "AB CD")
        precondition(LongRecordingRecord.sanitizeTitleScalars("A\u{2028}B\u{2029}C") == "A B C")
        precondition(LongRecordingRecord.sanitizeTitleScalars("  周会\t纪要\n总结  ") == "周会 纪要 总结")
        precondition(LongRecordingRecord.sanitizeTitleScalars("  👩\u{200D}💻  Weekly  Sync  ") == "👩\u{200D}💻 Weekly Sync")
        precondition(LongRecordingRecord.sanitizeTitleScalars("❤️  Café  Notes") == "❤️ Café Notes")

        // 2. renderMarkdown() YAML escaping & raw control/newline sanitization
        do {
            let mdRec = LongRecordingRecord(
                id: "md-escape-test",
                title: "C:\\path\\to \"Sync\"\nLine2\u{0000}\u{001B}!",
                createdAt: 1_797_500_000,
                updatedAt: 1_797_500_000,
                durationS: 12,
                status: "completed",
                audioPath: "/tmp/audio.wav",
                markdownPath: "/tmp/transcript.md",
                segments: [],
                rawText: "Body text.",
                cleanText: nil,
                asrModel: "test-asr",
                llmModel: nil
            )
            let rendered = mdRec.renderMarkdown()
            precondition(rendered.contains("title: \"C:\\\\path\\\\to \\\"Sync\\\" Line2!\""))
            precondition(rendered.contains("\n# C:\\path\\to \"Sync\" Line2!\n"))
            precondition(!rendered.contains("\u{0000}") && !rendered.contains("\u{001B}"))

            // Literal YAML escaping must not miss `"` or `\` followed by combining marks or variation selectors
            for (rawTitle, expectedYAMLTitle) in [
                ("a\"\u{0301}b", "a\\\"\u{0301}b"),
                ("a\\\u{0301}b", "a\\\\\u{0301}b"),
                ("\u{26A0}\u{FE0F} Plan \"v2\"", "\u{26A0}\u{FE0F} Plan \\\"v2\\\""),
            ] {
                let rec = LongRecordingRecord(
                    id: "md-literal-escape",
                    title: rawTitle,
                    createdAt: 1_797_500_000,
                    updatedAt: 1_797_500_000,
                    durationS: 1,
                    status: "completed",
                    audioPath: "/tmp/audio.wav",
                    markdownPath: "/tmp/transcript.md",
                    segments: [],
                    rawText: "Body",
                    cleanText: nil,
                    asrModel: "test-asr",
                    llmModel: nil
                )
                let md = rec.renderMarkdown()
                let expectedLine = "title: \"\(expectedYAMLTitle)\""
                precondition(md.split(separator: "\n", omittingEmptySubsequences: false).contains(Substring(expectedLine)))
            }
        }

        // 3. LongSessionCombiner.combine title sanitization & blank fallback
        do {
            let idC1 = "2026-12-20_09-00-00_c1"
            let idC2 = "2026-12-20_09-05-00_c2"
            let (_, aC1, mC1) = try store.prepareLongSessionDirectory(sessionID: idC1)
            let (_, aC2, mC2) = try store.prepareLongSessionDirectory(sessionID: idC2)
            try wavData.write(to: aC1)
            try wavData.write(to: aC2)
            let rC1 = LongRecordingRecord(
                id: idC1, title: "Part 1", createdAt: 1_797_650_000, updatedAt: 1_797_650_010,
                durationS: 0.5, status: "completed", audioPath: aC1.path, markdownPath: mC1.path,
                segments: [], rawText: "One", cleanText: nil, asrModel: "test", llmModel: nil
            )
            let rC2 = LongRecordingRecord(
                id: idC2, title: "Part 2", createdAt: 1_797_650_100, updatedAt: 1_797_650_110,
                durationS: 0.5, status: "completed", audioPath: aC2.path, markdownPath: mC2.path,
                segments: [], rawText: "Two", cleanText: nil, asrModel: "test", llmModel: nil
            )
            await store.upsertLongSessionAsync(rC1)
            await store.upsertLongSessionAsync(rC2)

            let sanitizedCombined = try await LongSessionCombiner.combine(
                store: store,
                ids: [idC1, idC2],
                title: "  Merged\r\nTitle\u{0000}!\u{001B}  ",
                deleteOriginals: false
            )
            precondition(sanitizedCombined.title == "Merged Title!")

            let fallbackCombinedResult = try await LongSessionCombiner.combineDetailed(
                store: store,
                ids: [idC1, idC2],
                title: "   \n\u{0000}\u{001B}  ",
                deleteOriginals: false
            )
            precondition(fallbackCombinedResult.combined.title.hasPrefix("Combined (2) · "))
            precondition(fallbackCombinedResult.deletedOriginalIDs.isEmpty)

            let destructiveCombined = try await LongSessionCombiner.combineDetailed(
                store: store,
                ids: [idC2, idC1],
                title: "Destructive Combine",
                deleteOriginals: true
            )
            precondition(destructiveCombined.combined.title == "Destructive Combine")
            precondition(destructiveCombined.deletedOriginalIDs == [idC1, idC2])
            precondition(store.getLongSession(id: idC1) == nil && store.getLongSession(id: idC2) == nil)

            _ = await store.deleteLongSessionAsync(id: sanitizedCombined.id)
            _ = await store.deleteLongSessionAsync(id: fallbackCombinedResult.combined.id)
            _ = await store.deleteLongSessionAsync(id: destructiveCombined.combined.id)
        }

        // 4. MurmStore.renameLongSessionAsync validation, live guard, no-op preservation & rollback
        do {
            let renameRoot = tmpRoot.appendingPathComponent("rename-store", isDirectory: true)
            let renameDBURL = renameRoot.appendingPathComponent("murm.db")
            let renameStore = MurmStore(dbURL: renameDBURL)

            // 4a. Valid rename preserves metadata and updates list, get, and transcript.md
            let idValid = "2026-12-20_10-00-00_valid"
            let (_, vAudio, vMD) = try renameStore.prepareLongSessionDirectory(sessionID: idValid)
            try wavData.write(to: vAudio)
            let origSegs = [TranscriptSegment(id: 0, startS: 0, endS: 5, text: "Hello Murm.")]
            let vRec = LongRecordingRecord(
                id: idValid, title: "Original Title", createdAt: 1_797_700_000, updatedAt: 1_797_700_010,
                durationS: 5, status: "completed", audioPath: vAudio.path, markdownPath: vMD.path,
                segments: origSegs, rawText: "Hello Murm.", cleanText: "Hello, Murm.",
                asrModel: "asr-m1", llmModel: "llm-m1"
            )
            let vSaved = await renameStore.upsertLongSessionAsync(vRec)
            precondition(vSaved)
            let validRenamed = await renameStore.renameLongSessionAsync(id: idValid, title: "  New\t\"Quoted\"\\Title\u{0000}  ")
            precondition(validRenamed?.title == "New \"Quoted\"\\Title")
            let vGot = renameStore.getLongSession(id: idValid)
            let vListed = await renameStore.listLongSessionsAsync().first { $0.id == idValid }
            precondition(vGot?.id == idValid && vGot?.title == "New \"Quoted\"\\Title")
            precondition(vGot?.audioPath == vAudio.path && vGot?.markdownPath == vMD.path)
            precondition(vGot?.segments == origSegs && vGot?.cleanText == "Hello, Murm.")
            precondition(vGot?.asrModel == "asr-m1" && vGot?.llmModel == "llm-m1")
            precondition(vListed == vGot)
            let vMDText = try String(contentsOf: vMD, encoding: .utf8)
            precondition(vMDText.contains("title: \"New \\\"Quoted\\\"\\\\Title\""))
            precondition(vMDText.contains("\n# New \"Quoted\"\\Title\n"))

            // Missing ID & blank/control-only titles return nil
            let missingRes = await renameStore.renameLongSessionAsync(id: "missing-id", title: "X")
            let blankRes = await renameStore.renameLongSessionAsync(id: idValid, title: "   \n\t  ")
            let ctrlRes = await renameStore.renameLongSessionAsync(id: idValid, title: "\u{0000}\u{001B}")
            precondition(missingRes == nil && blankRes == nil && ctrlRes == nil)

            // Canonical no-op preserves updatedAt and exact transcript.md bytes
            let tsBeforeCanon = vGot!.updatedAt
            let bytesBeforeCanon = try Data(contentsOf: vMD)
            let canonNoOp = await renameStore.renameLongSessionAsync(id: idValid, title: "  New\t\"Quoted\"\\Title  ")
            precondition(canonNoOp?.updatedAt == tsBeforeCanon && canonNoOp?.title == vGot?.title)
            let bytesAfterCanon = try Data(contentsOf: vMD)
            precondition(bytesAfterCanon == bytesBeforeCanon)

            // 4b. Live-row guard (allowLive: false refuses recording & paused)
            for liveStatus in ["recording", "paused"] {
                let idLive = "2026-12-20_10-05-00_\(liveStatus)"
                let (_, lAudio, lMD) = try renameStore.prepareLongSessionDirectory(sessionID: idLive)
                let lRec = LongRecordingRecord(
                    id: idLive, title: "Live Title", createdAt: 1_797_700_100, updatedAt: 1_797_700_100,
                    durationS: 1, status: liveStatus, audioPath: lAudio.path, markdownPath: lMD.path,
                    segments: [], rawText: "", cleanText: nil, asrModel: "test", llmModel: nil
                )
                let lSaved = await renameStore.upsertLongSessionAsync(lRec)
                precondition(lSaved)
                let mdBeforeLive = try Data(contentsOf: lMD)
                let refusedLive = await renameStore.renameLongSessionAsync(id: idLive, title: "Should Refuse")
                precondition(refusedLive == nil)
                precondition(renameStore.getLongSession(id: idLive)?.title == "Live Title")
                let mdAfterLive = try Data(contentsOf: lMD)
                precondition(mdAfterLive == mdBeforeLive)
                let allowedLive = await renameStore.renameLongSessionAsync(id: idLive, title: "Allowed Live", allowLive: true)
                precondition(allowedLive?.title == "Allowed Live")
            }

            // 4c. Untouched legacy no-op preserves repeated spaces/tabs title, updatedAt, and ## Summary byte-for-byte
            let idLegacyNoOp = "2026-12-20_10-10-00_legacynoop"
            let (_, lnAudio, lnMD) = try renameStore.prepareLongSessionDirectory(sessionID: idLegacyNoOp)
            let legacyRawMD = """
            ---
            id: \(idLegacyNoOp)
            title: "Legacy  \t  Session"
            ---

            # Legacy  \t  Session

            ## Summary

            Keep me byte-for-byte identical.

            ## Transcript

            Raw line.
            """
            let legacyMDBytes = Data(legacyRawMD.utf8)
            let lnRec = LongRecordingRecord(
                id: idLegacyNoOp, title: "Legacy  \t  Session", createdAt: 1_797_700_200, updatedAt: 1_797_700_250,
                durationS: 10, status: "completed", audioPath: lnAudio.path, markdownPath: lnMD.path,
                segments: [], rawText: "Raw line.", cleanText: nil, asrModel: "legacy-asr", llmModel: nil
            )
            let lnSaved = await renameStore.upsertLongSessionAsync(lnRec)
            precondition(lnSaved)
            try legacyMDBytes.write(to: lnMD, options: .atomic)
            let noOpRes = await renameStore.renameLongSessionAsync(id: idLegacyNoOp, title: "Legacy  \t  Session")
            precondition(noOpRes?.title == "Legacy  \t  Session")
            precondition(noOpRes?.updatedAt == 1_797_700_250)
            let lnMDAfterNoOp = try Data(contentsOf: lnMD)
            precondition(lnMDAfterNoOp == legacyMDBytes)

            // 4d. SQLite BEFORE UPDATE abort trigger fails cleanly without touching transcript.md
            var rawRDB: OpaquePointer?
            precondition(sqlite3_open(renameDBURL.path, &rawRDB) == SQLITE_OK && rawRDB != nil)
            defer { sqlite3_close(rawRDB) }
            precondition(sqlite3_exec(rawRDB, """
                CREATE TRIGGER fail_rename_update BEFORE UPDATE OF title ON long_sessions
                WHEN NEW.id = '\(idLegacyNoOp)'
                BEGIN SELECT RAISE(ABORT, 'simulated update failure'); END;
                """, nil, nil, nil) == SQLITE_OK)
            let abortedSQL = await renameStore.renameLongSessionAsync(id: idLegacyNoOp, title: "Should Abort SQL")
            precondition(abortedSQL == nil)
            precondition(renameStore.getLongSession(id: idLegacyNoOp)?.title == "Legacy  \t  Session")
            let lnMDAfterSQLAbort = try Data(contentsOf: lnMD)
            precondition(lnMDAfterSQLAbort == legacyMDBytes)
            precondition(sqlite3_exec(rawRDB, "DROP TRIGGER fail_rename_update;", nil, nil, nil) == SQLITE_OK)

            // 4e. Unwritable markdown path (read-only parent dir) rolls back SQLite cleanly
            let idRO = "2026-12-20_10-15-00_readonly"
            let (roFolder, roAudio, roMD) = try renameStore.prepareLongSessionDirectory(sessionID: idRO)
            let roRec = LongRecordingRecord(
                id: idRO, title: "RO Original", createdAt: 1_797_700_300, updatedAt: 1_797_700_300,
                durationS: 3, status: "completed", audioPath: roAudio.path, markdownPath: roMD.path,
                segments: [], rawText: "RO text.", cleanText: nil, asrModel: "test", llmModel: nil
            )
            let roSaved = await renameStore.upsertLongSessionAsync(roRec)
            precondition(roSaved)
            let roBytesBefore = try Data(contentsOf: roMD)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roFolder.path)
            let roAttempt = await renameStore.renameLongSessionAsync(id: idRO, title: "Should Fail RO")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roFolder.path)
            // When running as root, chmod 0555 may still allow writes; assert consistency accordingly.
            if geteuid() != 0 {
                precondition(roAttempt == nil)
                precondition(renameStore.getLongSession(id: idRO)?.title == "RO Original")
                let roBytesAfter = try Data(contentsOf: roMD)
                precondition(roBytesAfter == roBytesBefore)
            }

            // Directory-at-file-path fails cleanly and preserves SQLite title
            let idDirMD = "2026-12-20_10-16-00_dirmd"
            let (dirMDFolder, dirMDAudio, _) = try renameStore.prepareLongSessionDirectory(sessionID: idDirMD)
            let badMDPath = dirMDFolder.appendingPathComponent("transcript.md")
            try FileManager.default.createDirectory(at: badMDPath, withIntermediateDirectories: true)
            let dirRec = LongRecordingRecord(
                id: idDirMD, title: "DirMD Original", createdAt: 1_797_700_350, updatedAt: 1_797_700_350,
                durationS: 1, status: "completed", audioPath: dirMDAudio.path, markdownPath: badMDPath.path,
                segments: [], rawText: "", cleanText: nil, asrModel: "test", llmModel: nil
            )
            // Note: upsert also tries to write MD so seed row directly in SQLite.
            let dirIns = "INSERT INTO long_sessions (id, title, created_at, updated_at, duration_s, status, audio_path, markdown_path, segments_json, raw_text, clean_text, asr_model, llm_model) VALUES ('\(idDirMD)', 'DirMD Original', 1797700350, 1797700350, 1, 'completed', '\(dirRec.audioPath)', '\(dirRec.markdownPath)', '[]', '', NULL, 'test', NULL);"
            precondition(sqlite3_exec(rawRDB, dirIns, nil, nil, nil) == SQLITE_OK)
            let dirAttempt = await renameStore.renameLongSessionAsync(id: idDirMD, title: "Should Fail DirMD")
            precondition(dirAttempt == nil)
            precondition(renameStore.getLongSession(id: idDirMD)?.title == "DirMD Original")

            // 4f. Post-markdown-write COMMIT failure hook rolls back SQLite AND restores exact previous legacy bytes
            renameStore.onBeforeLongSessionCommitForTesting = { throw SimulatedCommitError() }
            let commitFailRename = await renameStore.renameLongSessionAsync(id: idLegacyNoOp, title: "Should Rollback Both")
            renameStore.onBeforeLongSessionCommitForTesting = nil
            precondition(commitFailRename == nil)
            precondition(renameStore.getLongSession(id: idLegacyNoOp)?.title == "Legacy  \t  Session")
            precondition(renameStore.getLongSession(id: idLegacyNoOp)?.updatedAt == 1_797_700_250)
            let lnMDAfterRollback = try Data(contentsOf: lnMD)
            precondition(lnMDAfterRollback == legacyMDBytes)

            // Post-markdown-write COMMIT failure on brand-new session removes newly created transcript.md
            let idNewFail = "2026-12-20_10-20-00_newfail"
            let (_, nfAudio, nfMD) = try renameStore.prepareLongSessionDirectory(sessionID: idNewFail)
            let nfRec = LongRecordingRecord(
                id: idNewFail, title: "Brand New", createdAt: 1_797_700_400, updatedAt: 1_797_700_400,
                durationS: 0, status: "completed", audioPath: nfAudio.path, markdownPath: nfMD.path,
                segments: [], rawText: "", cleanText: nil, asrModel: "test", llmModel: nil
            )
            precondition(!FileManager.default.fileExists(atPath: nfMD.path))
            renameStore.onBeforeLongSessionCommitForTesting = { throw SimulatedCommitError() }
            let nfSaved = await renameStore.upsertLongSessionAsync(nfRec)
            renameStore.onBeforeLongSessionCommitForTesting = nil
            precondition(!nfSaved)
            precondition(renameStore.getLongSession(id: idNewFail) == nil)
            precondition(!FileManager.default.fileExists(atPath: nfMD.path))
        }

        // 5. LongRecordingSession.updateTitle actor re-entrancy & serialization tests
        do {
            // 5a. While rename A is paused inside persistRecordFn, reads & emitted updates show Original.
            //     When A fails, competing rename B commits cleanly.
            let actID1 = "2026-12-20_11-00-00_actor1"
            let (_, a1Audio, a1MD) = try store.prepareLongSessionDirectory(sessionID: actID1)
            let a1Writer = try StreamingWAVWriter(url: a1Audio, sampleRate: 16_000, channels: 1)
            let a1Record = LongRecordingRecord(
                id: actID1, title: "Original Live", createdAt: 1_797_710_000, updatedAt: 1_797_710_000,
                durationS: 0, status: "recording", audioPath: a1Audio.path, markdownPath: a1MD.path,
                segments: [], rawText: "", cleanText: nil, asrModel: "test", llmModel: nil
            )
            let emitted1 = LockedBox<[LongRecordingUpdate]>([])
            let barrierA = RenameBarrier()
            let queueSignal1 = GateQueueSignal()
            let persistCountA = LockedBox<Int>(0)
            let persistedHistory1 = LockedBox<[(title: String, status: String)]>([])

            let actSession1 = LongRecordingSession(
                config: MurmConfig(), store: store, asr: asrStub, record: a1Record, wavWriter: a1Writer, ws: nil,
                onUpdate: { upd in emitted1.withLock { $0.append(upd) } },
                persistRecordFn: { rec in
                    persistedHistory1.withLock { $0.append((rec.title, rec.status)) }
                    if rec.title == "Title A" {
                        await barrierA.enterAndWait()
                        persistCountA.withLock { $0 += 1 }
                        return false // simulate persistence failure for A
                    }
                    return await store.upsertLongSessionAsync(rec)
                },
                onStoreWriteGateQueuedForTesting: { _ in queueSignal1.noteQueued() }
            )
            let (as1, ac1) = AsyncStream<Data>.makeStream()
            await actSession1.start(pcmStream: as1)

            let taskA = Task { await actSession1.updateTitle("Title A") }
            await barrierA.waitUntilEntered()
            // While A is blocked mid-persist, actor still exposes ONLY committed original title
            let midRead = await actSession1.currentRecord()
            precondition(midRead.title == "Original Live")
            precondition(emitted1.withLock { $0.allSatisfy { $0.record.title == "Original Live" } })

            // Queue competing rename B behind A and wait deterministically until it enters the gate queue
            let taskB = Task { await actSession1.updateTitle("  Title\nB  ") }
            await queueSignal1.waitUntilQueued(count: 1)
            barrierA.release()
            let resA = await taskA.value
            let resB = await taskB.value
            precondition(resA == .failed)
            precondition(persistCountA.withLock { $0 } == 1)
            guard case .updated(let recB, let revB, let changedB) = resB else {
                fatalError("Expected rename B to succeed after A failed, got \(resB)")
            }
            precondition(recB.title == "Title B" && changedB && revB > 0)
            precondition(store.getLongSession(id: actID1)?.title == "Title B")
            let mdB = try String(contentsOf: a1MD, encoding: .utf8)
            precondition(mdB.contains("# Title B"))
            let history1 = persistedHistory1.withLock { $0.map(\.title) }
            precondition(history1 == ["Original Live", "Title A", "Title B"])

            // Duplicate rename returning changed == false
            let dupB = await actSession1.updateTitle("  Title\tB  ")
            guard case .updated(let dupRec, let dupRev, let dupChanged) = dupB else {
                fatalError("Expected duplicate rename B to return unchanged")
            }
            precondition(dupRec.title == "Title B" && !dupChanged && dupRev == revB)

            // Pause during in-flight rename C preserves paused status + title C across DB, MD, and actor
            let barrierC = RenameBarrier()
            let queueSignal2 = GateQueueSignal()
            let persistedHistory2 = LockedBox<[(title: String, status: String)]>([])
            let actID2 = "2026-12-20_11-05-00_actor2"
            let (_, a2Audio, a2MD) = try store.prepareLongSessionDirectory(sessionID: actID2)
            let a2Writer = try StreamingWAVWriter(url: a2Audio, sampleRate: 16_000, channels: 1)
            let a2Record = LongRecordingRecord(
                id: actID2, title: "Before Pause", createdAt: 1_797_710_100, updatedAt: 1_797_710_100,
                durationS: 0, status: "recording", audioPath: a2Audio.path, markdownPath: a2MD.path,
                segments: [], rawText: "", cleanText: nil, asrModel: "test", llmModel: nil
            )
            let actSession2 = LongRecordingSession(
                config: MurmConfig(), store: store, asr: asrStub, record: a2Record, wavWriter: a2Writer, ws: nil,
                onUpdate: { _ in },
                persistRecordFn: { rec in
                    persistedHistory2.withLock { $0.append((rec.title, rec.status)) }
                    if rec.title == "Title C" && rec.status == "recording" {
                        await barrierC.enterAndWait()
                    }
                    return await store.upsertLongSessionAsync(rec)
                },
                onStoreWriteGateQueuedForTesting: { _ in queueSignal2.noteQueued() }
            )
            let (as2, ac2) = AsyncStream<Data>.makeStream()
            await actSession2.start(pcmStream: as2)
            let taskC = Task { await actSession2.updateTitle("Title C") }
            await barrierC.waitUntilEntered()
            let pauseTask = Task { await actSession2.pause() }
            await queueSignal2.waitUntilQueued(count: 1)
            barrierC.release()
            let resC = await taskC.value
            await pauseTask.value
            guard case .updated(let recC, _, let changedC) = resC else {
                fatalError("Expected rename C to succeed, got \(resC)")
            }
            precondition(recC.title == "Title C" && changedC)
            let afterPause = await actSession2.currentRecord()
            precondition(afterPause.title == "Title C" && afterPause.status == "paused")
            let dbPause = store.getLongSession(id: actID2)
            precondition(dbPause?.title == "Title C" && dbPause?.status == "paused")
            let mdPause = try String(contentsOf: a2MD, encoding: .utf8)
            precondition(mdPause.contains("# Title C") && mdPause.contains("status: paused"))
            let lastPersisted2 = persistedHistory2.withLock { $0.last }
            precondition(lastPersisted2?.title == "Title C" && lastPersisted2?.status == "paused")

            // finish() started while rename D is in flight: late updateTitle returns .notActive,
            // finish() waits for accepted D, and final persisted record + MD preserve D's title.
            let barrierD = RenameBarrier()
            let queueSignal3 = GateQueueSignal()
            let persistedHistory3 = LockedBox<[(title: String, status: String)]>([])
            let actID3 = "2026-12-20_11-10-00_actor3"
            let (_, a3Audio, a3MD) = try store.prepareLongSessionDirectory(sessionID: actID3)
            let a3Writer = try StreamingWAVWriter(url: a3Audio, sampleRate: 16_000, channels: 1)
            let a3Record = LongRecordingRecord(
                id: actID3, title: "Before Finish", createdAt: 1_797_710_200, updatedAt: 1_797_710_200,
                durationS: 0, status: "recording", audioPath: a3Audio.path, markdownPath: a3MD.path,
                segments: [], rawText: "", cleanText: nil, asrModel: "test", llmModel: nil
            )
            let actSession3 = LongRecordingSession(
                config: MurmConfig(), store: store, asr: asrStub, record: a3Record, wavWriter: a3Writer, ws: nil,
                onUpdate: { _ in },
                persistRecordFn: { rec in
                    persistedHistory3.withLock { $0.append((rec.title, rec.status)) }
                    if rec.title == "Title D" && rec.status == "recording" {
                        await barrierD.enterAndWait()
                    }
                    return await store.upsertLongSessionAsync(rec)
                },
                onStoreWriteGateQueuedForTesting: { _ in queueSignal3.noteQueued() }
            )
            let (as3, ac3) = AsyncStream<Data>.makeStream()
            await actSession3.start(pcmStream: as3)
            let taskD = Task { await actSession3.updateTitle("Title D") }
            await barrierD.waitUntilEntered()
            ac3.finish()
            let finishTask = Task { await actSession3.finish() }
            await queueSignal3.waitUntilQueued(count: 1)
            // Late rename while finish() is stopping returns .notActive immediately
            let lateRes = await actSession3.updateTitle("Too Late")
            precondition(lateRes == .notActive)
            barrierD.release()
            let resD = await taskD.value
            let finishedD = await finishTask.value
            guard case .updated(let recD, _, let changedD) = resD else {
                fatalError("Expected rename D to succeed before finish, got \(resD)")
            }
            precondition(recD.title == "Title D" && changedD)
            precondition(finishedD.status == "completed" && finishedD.title == "Title D")
            precondition(store.getLongSession(id: actID3)?.title == "Title D")
            precondition(store.getLongSession(id: actID3)?.status == "completed")
            let mdD = try String(contentsOf: a3MD, encoding: .utf8)
            precondition(mdD.contains("# Title D") && mdD.contains("status: completed"))
            let lastPersisted3 = persistedHistory3.withLock { $0.last }
            precondition(lastPersisted3?.title == "Title D" && lastPersisted3?.status == "completed")
            let afterFinishRes = await actSession3.updateTitle("After Finish")
            precondition(afterFinishRes == .notActive)

            // Clean up actor test sessions
            ac1.finish()
            _ = await actSession1.finish()
            ac2.finish()
            _ = await actSession2.finish()
            _ = await store.deleteLongSessionAsync(id: actID1)
            _ = await store.deleteLongSessionAsync(id: actID2)
            _ = await store.deleteLongSessionAsync(id: actID3)
        }

        // 6. LongSessionListState & LongRenameEditorState state-machine checks
        do {
            func makeRec(_ id: String, title: String, updatedAt: Double, clean: String? = nil, llm: String? = nil) -> LongRecordingRecord {
                LongRecordingRecord(
                    id: id, title: title, createdAt: 1_797_800_000, updatedAt: updatedAt,
                    durationS: 10, status: "completed", audioPath: "/tmp/\(id).wav", markdownPath: "/tmp/\(id).md",
                    segments: [], rawText: "raw", cleanText: clean, asrModel: "asr", llmModel: llm
                )
            }

            var listState = LongSessionListState()
            let gen1 = listState.advanceLiveGeneration()
            let r1Rev2 = makeRec("s1", title: "Rev 2", updatedAt: 20)
            let r1Rev1 = makeRec("s1", title: "Rev 1", updatedAt: 10)
            precondition(listState.applyLiveUpdate(genID: gen1, revision: 2, record: r1Rev2))
            precondition(!listState.applyLiveUpdate(genID: gen1, revision: 1, record: r1Rev1)) // out-of-order rejected
            precondition(listState.activeLiveRecord?.title == "Rev 2")
            let gen2 = listState.advanceLiveGeneration()
            precondition(gen2 != gen1 && listState.activeLiveRecord == nil && listState.lastAppliedLiveRevision == 0)
            precondition(!listState.applyLiveUpdate(genID: gen1, revision: 99, record: r1Rev2)) // stale generation rejected

            // Stale refresh invalidated after mutation
            let staleToken = listState.beginRefresh()
            listState.upsert(makeRec("s2", title: "Initial", updatedAt: 100))
            precondition(!listState.applyRefresh(token: staleToken, fetched: []))
            precondition(listState.sessions.contains { $0.id == "s2" })
            let freshToken = listState.beginRefresh()
            precondition(listState.applyRefresh(token: freshToken, fetched: [makeRec("s2", title: "Initial", updatedAt: 100)]))

            // Independent merge: rename preserves cleanText/llmModel; post-process preserves title; neither resurrects deleted
            let mergedPP = listState.mergeExistingPostProcess(makeRec("s2", title: "Stale Title", updatedAt: 120, clean: "Cleaned", llm: "gemma"))
            precondition(mergedPP?.title == "Initial" && mergedPP?.cleanText == "Cleaned" && mergedPP?.llmModel == "gemma")
            let mergedRename = listState.mergeExistingRename(makeRec("s2", title: "Renamed", updatedAt: 130, clean: nil, llm: nil))
            precondition(mergedRename?.title == "Renamed" && mergedRename?.cleanText == "Cleaned" && mergedRename?.llmModel == "gemma")
            precondition(mergedRename?.updatedAt == 130)
            let olderRename = listState.mergeExistingRename(makeRec("s2", title: "Renamed2", updatedAt: 50))
            precondition(olderRename?.title == "Renamed2" && olderRename?.updatedAt == 130)

            listState.removeSession(id: "s2")
            precondition(listState.mergeExistingRename(makeRec("s2", title: "Ghost", updatedAt: 200)) == nil)
            precondition(listState.mergeExistingPostProcess(makeRec("s2", title: "Ghost", updatedAt: 200, clean: "X")) == nil)
            precondition(!listState.sessions.contains { $0.id == "s2" })

            // Mutual exclusion
            listState.renamingIDs.insert("a")
            listState.deletingIDs.insert("b")
            listState.combiningIDs.insert("c")
            precondition(!listState.canStartRename(id: "a") && !listState.canStartRename(id: "b") && !listState.canStartRename(id: "c") && listState.canStartRename(id: "d"))
            precondition(!listState.canStartDelete(id: "a") && !listState.canStartDelete(id: "b") && !listState.canStartDelete(id: "c") && listState.canStartDelete(id: "d"))
            precondition(!listState.canStartCombine(ids: ["a", "d"]))
            precondition(!listState.canStartCombine(ids: ["b", "d"]))
            precondition(!listState.canStartCombine(ids: ["c", "d"]))
            precondition(listState.canStartCombine(ids: ["d", "e"]))

            // Synchronous applyCombine survives intervening live update dropping a refresh
            var combineState = LongSessionListState()
            let cGen = combineState.advanceLiveGeneration()
            combineState.sessions = [
                makeRec("o1", title: "Orig 1", updatedAt: 10),
                makeRec("o2", title: "Orig 2", updatedAt: 20),
                makeRec("u1", title: "Unrelated", updatedAt: 30),
            ]
            let combinedRec = makeRec("comb1", title: "Combined 1+2", updatedAt: 40)
            combineState.applyCombine(combined: combinedRec, deletedOriginalIDs: ["o1", "o2"])
            let postCombineRefreshToken = combineState.beginRefresh()
            let liveRec1 = LongRecordingRecord(
                id: "live1", title: "Live Now", createdAt: 1_797_800_100, updatedAt: 50,
                durationS: 42.5, status: "recording", audioPath: "/tmp/live1.wav", markdownPath: "/tmp/live1.md",
                segments: [TranscriptSegment(id: 0, startS: 0, endS: 42.5, text: "Live text")],
                rawText: "Live text", cleanText: nil, asrModel: "asr", llmModel: nil
            )
            precondition(combineState.applyLiveUpdate(genID: cGen, revision: 1, record: liveRec1))
            // Refresh started right after combine is dropped by the intervening live update
            precondition(!combineState.applyRefresh(token: postCombineRefreshToken, fetched: [makeRec("o1", title: "Ghost", updatedAt: 10)]))
            precondition(combineState.sessions.contains { $0.id == "comb1" })
            precondition(!combineState.sessions.contains { $0.id == "o1" || $0.id == "o2" })
            precondition(combineState.sessions.contains { $0.id == "live1" })

            // Intervening unrelated rename & post-process after combine preserve both combined and unrelated updates
            precondition(combineState.mergeExistingRename(makeRec("u1", title: "Unrelated Renamed", updatedAt: 60)) != nil)
            precondition(combineState.mergeExistingPostProcess(makeRec("u1", title: "Stale Title", updatedAt: 70, clean: "Clean U1", llm: "qwen")) != nil)
            let u1After = combineState.sessions.first { $0.id == "u1" }
            precondition(u1After?.title == "Unrelated Renamed" && u1After?.cleanText == "Clean U1" && u1After?.llmModel == "qwen")
            precondition(combineState.sessions.contains { $0.id == "comb1" })
            precondition(!combineState.sessions.contains { $0.id == "o1" || $0.id == "o2" })

            // applyRefresh overlays activeLiveRecord when disk snapshot is stale (lower duration) OR missing live row
            let overlayToken1 = combineState.beginRefresh()
            let staleDiskLive = LongRecordingRecord(
                id: "live1", title: "Old Disk Title", createdAt: 1_797_800_100, updatedAt: 35,
                durationS: 10.0, status: "recording", audioPath: "/tmp/live1.wav", markdownPath: "/tmp/live1.md",
                segments: [], rawText: "", cleanText: nil, asrModel: "asr", llmModel: nil
            )
            precondition(combineState.applyRefresh(token: overlayToken1, fetched: [staleDiskLive, combinedRec]))
            let overlaid1 = combineState.sessions.first { $0.id == "live1" }
            precondition(overlaid1?.title == "Live Now" && overlaid1?.durationS == 42.5 && overlaid1?.segments.count == 1)

            let overlayToken2 = combineState.beginRefresh()
            precondition(combineState.applyRefresh(token: overlayToken2, fetched: [combinedRec]))
            let overlaid2 = combineState.sessions.first { $0.id == "live1" }
            precondition(overlaid2?.title == "Live Now" && overlaid2?.durationS == 42.5)
            precondition(combineState.sessions.contains { $0.id == "comb1" })

            // LongRenameEditorState
            let sA = makeRec("a", title: "Alpha", updatedAt: 1)
            let sB = makeRec("b", title: "Beta  \t  Legacy", updatedAt: 2)
            var ed = LongRenameEditorState()
            precondition(ed.beginInlineEdit(session: sA))
            precondition(ed.inlineSessionID == "a" && ed.inlineDraft == "Alpha")

            // Empty validation
            ed.inlineDraft = "  \n\u{0000} "
            precondition(ed.prepareInlineSubmit(currentTitle: "Alpha") == .empty)
            precondition(ed.inlineError != nil)

            // Untouched & canonical no-op
            ed.inlineDraft = "  Alpha\t "
            precondition(ed.prepareInlineSubmit(currentTitle: "Alpha") == .noOp(sessionID: "a"))
            precondition(ed.inlineSessionID == nil)
            precondition(ed.beginInlineEdit(session: sB))
            precondition(ed.prepareInlineSubmit(currentTitle: sB.title) == .noOp(sessionID: "b"))
            precondition(ed.inlineSessionID == nil)

            // openSheet cancels active inline edit
            precondition(ed.beginInlineEdit(session: sA))
            precondition(ed.openSheet(session: sB))
            precondition(ed.inlineSessionID == nil && ed.sheetSession?.id == "b")
            // beginInlineEdit refused while sheet open
            precondition(!ed.beginInlineEdit(session: sA))

            // Sheet double-submit guard, cancel blocked during submit, stale token ignored, failed preserves editor
            ed.sheetDraft = "Beta New"
            guard case .proceed(let sid, let draft, let tok1) = ed.prepareSheetSubmit() else {
                fatalError("Expected proceed for sheet submit")
            }
            precondition(sid == "b" && draft == "Beta New" && ed.isSubmitting)
            precondition(ed.prepareSheetSubmit() == .blocked)
            precondition(!ed.openSheet(session: sA))
            precondition(!ed.beginInlineEdit(session: sA))
            ed.dismissSheet()
            precondition(ed.sheetSession?.id == "b") // cannot dismiss while submitting
            precondition(ed.finishSubmit(token: tok1 &+ 99, outcome: .renamed(makeRec("b", title: "X", updatedAt: 5))) == .ignored)
            precondition(ed.finishSubmit(token: tok1, outcome: .failed("Disk full")) == .failed("Disk full"))
            precondition(!ed.isSubmitting && ed.sheetSession?.id == "b" && ed.sheetError == "Disk full")

            // Retry succeeds
            ed.sheetDraft = "Beta Fixed"
            guard case .proceed(_, _, let tok2) = ed.prepareSheetSubmit() else {
                fatalError("Expected proceed for retry")
            }
            precondition(ed.finishSubmit(token: tok2, outcome: .renamed(makeRec("b", title: "Beta Fixed", updatedAt: 6))) == .completedChanged(sessionID: "b"))
            precondition(ed.sheetSession == nil && ed.sheetError == nil && !ed.isSubmitting)

            // Inline cancel & displayed session change
            precondition(ed.beginInlineEdit(session: sA))
            ed.cancelInlineEdit()
            precondition(ed.inlineSessionID == nil)
            precondition(ed.beginInlineEdit(session: sA))
            ed.handleDisplayedSessionChange(newSessionID: "b")
            precondition(ed.inlineSessionID == nil)
            precondition(ed.beginInlineEdit(session: sA))
            ed.inlineDraft = "Alpha 2"
            guard case .proceed(_, _, let tok3) = ed.prepareInlineSubmit(currentTitle: "Alpha") else {
                fatalError("Expected proceed for inline submit")
            }
            ed.handleDisplayedSessionChange(newSessionID: "b") // kept while submitting
            precondition(ed.inlineSessionID == "a")
            precondition(ed.finishSubmit(token: tok3, outcome: .unchanged(sA)) == .completedUnchanged(sessionID: "a"))
            precondition(ed.inlineSessionID == nil && !ed.isSubmitting)
        }

        print("Pipeline, glossary guard, snippets, metrics, and long recording checks passed")
    }
}
