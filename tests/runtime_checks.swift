import Foundation
import SQLite3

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

        print("Pipeline, glossary guard, snippets, metrics, and long recording checks passed")
    }
}
