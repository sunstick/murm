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

#if CAPTURE_RACE_CHECKS
@main
enum CaptureRaceChecks {
    enum Stop: CaseIterable { case cancel, release, tapTwo, longStop, resumeStop }

    @MainActor
    static func checkPendingStart(_ action: Stop) async throws {
        let audio = AudioCapture()
        let token: UInt64 = 1
        if action == .resumeStop {
            try await audio.startAsync(sessionToken: token)
            let paused = await audio.stopAndFlushTailToCallbackWithStatusAsync(sessionToken: token)
            precondition(paused && !audio.hasLiveInput)
        }

        // Queue the next MainActor event before starting, and prevent the device from opening
        // until the stop has cancelled the pending request. A missed stop fails the token check.
        audio.testLifecycleQueue.suspend()
        let nextEvent = Task { @MainActor in
            precondition(audio.reservedToken == token, "Stop arrived before reservation: \(action)")
            switch action {
            case .cancel:
                audio.stop(sessionToken: token)
            case .release:
                let drained = await audio.stopAndDrainTailWithStatusAsync(sessionToken: token)
                precondition(!drained.timedOut && drained.data.isEmpty)
            case .tapTwo:
                audio.stop(sessionToken: token)
                try await audio.startAsync(sessionToken: token + 1)
                audio.stop(sessionToken: token)
                precondition(audio.reservedToken == token + 1 && audio.hasLiveInput)
                audio.stop(sessionToken: token + 1)
            case .longStop, .resumeStop:
                let ok = await audio.stopAndFlushTailToCallbackWithStatusAsync(sessionToken: token)
                precondition(ok)
            }
        }
        do {
            try await audio.startAsync(sessionToken: token)
            preconditionFailure("Pending start survived \(action)")
        } catch is CancellationError {}
        audio.testLifecycleQueue.resume()
        try await nextEvent.value
        precondition(!audio.hasLiveInput && audio.reservedToken == nil, "Leaked input after \(action)")
    }

    static func checkJoinedFlush() async throws {
        let audio = AudioCapture()
        let tail = Data(repeating: 0x77, count: 1600)
        let received = LockedBox<[Data]>([])
        audio.onPCMChunk = { data, token in
            precondition(token == 5)
            received.withLock { $0.append(data) }
        }
        try await audio.startAsync(sessionToken: 5)
        audio.testLifecycleQueue.suspend() // Disposal cannot win the drain.
        let admitted = DispatchSemaphore(value: 0)
        let allowEnqueue = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let accepted = audio.admitTestBuffer(tail) {
                admitted.signal()
                precondition(allowEnqueue.wait(timeout: .now() + 8) == .success)
            }
            precondition(accepted)
        }
        precondition(admitted.wait(timeout: .now() + 2) == .success)
        let returned = DispatchSemaphore(value: 0)
        @Sendable func flush() async -> Bool {
            let ok = await audio.stopAndFlushTailToCallbackWithStatusAsync(sessionToken: 5)
            returned.signal()
            precondition(received.withLock { $0 == [tail] }, "Sink finished before tail delivery")
            return ok
        }
        let pause = Task.detached { await flush() }
        let stop = Task.detached { await flush() }
        precondition(audio.flushJoined.wait(timeout: .now() + 2) == .success)
        // Hold admission past the default 1.5 s teardown timeout. Neither caller may finish.
        precondition(returned.wait(timeout: .now() + 1.7) == .timedOut)
        allowEnqueue.signal()
        let (pauseOK, stopOK) = await (pause.value, stop.value)
        precondition(!pauseOK && !stopOK)
        audio.testLifecycleQueue.resume()
        precondition(!audio.hasLiveInput)
        precondition(received.withLock { $0 == [tail] }, "Late disposal duplicated the tail")
        print("Joined pause and stop delivered 1,600/1,600 bytes once before either returned")
    }

    static func main() async throws {
        for action in Stop.allCases {
            for _ in 0..<100 { try await checkPendingStart(action) }
            print("Queued \(action) leaked 0/100 fake inputs")
        }
        try await checkJoinedFlush()
    }
}
#else
private struct SimulatedCommitError: Error {}

// tests/run.sh builds only the runtime sources. Compile the production capture orchestration
// separately with a fake input device so these races are checked without microphone permission.
private func runCaptureRaceChecks() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("capture-checks")
    let source = "macos/Sources/MurmApp"
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    compiler.arguments = [
        "swiftc", "-D", "CAPTURE_RACE_CHECKS", #filePath, "\(source)/AudioCapture.swift",
        "\(source)/Runtime/CaptureStartupMetrics.swift", "-o", executable.path
    ]
    try compiler.run()
    compiler.waitUntilExit()
    precondition(compiler.terminationStatus == 0, "Cannot compile capture race checks")
    let checks = Process()
    checks.executableURL = executable
    try checks.run()
    checks.waitUntilExit()
    precondition(checks.terminationStatus == 0, "Capture race checks failed")
}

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

        // Deterministic cleanup: ASCII-aware full-run spaced-acronym canonicalization.
        precondition(Prompts.deterministicCleanup("我发现这个版本的A S R模型") == "我发现这个版本的ASR模型")
        precondition(Prompts.deterministicCleanup("A S R的准确率") == "ASR的准确率")
        precondition(Prompts.deterministicCleanup("帮我看下P R吧") == "帮我看下PR吧")
        precondition(Prompts.deterministicCleanup("用 H T T P S 和 J S O N 传 G G U F") == "用 HTTPS 和 JSON 传 GGUF")
        precondition(Prompts.deterministicCleanup("A   S   R") == "ASR")
        precondition(Prompts.deterministicCleanup("“Vimo”是“V E N M O”。") == "“Vimo”是“V E N M O”。")
        precondition(Prompts.deterministicCleanup("我发现现在这个版本的A A S R模型") == "我发现现在这个版本的A A S R模型")
        precondition(Prompts.deterministicCleanup("重复 A A 和 X X 保留") == "重复 A A 和 X X 保留")
        precondition(Prompts.deterministicCleanup("A\nS\nR") == "A\nS\nR")
        precondition(Prompts.deterministicCleanup("我的 S G L 服务", knownTerms: ["SGL (sglang)"]) == "我的 SGL 服务")
        precondition(Prompts.deterministicCleanup("“V E N M O”", knownTerms: ["Venmo (支付)"]) == "“V E N M O”")
        precondition(Prompts.deterministicCleanup("U S B-C 和 Q A/Q C") == "USB-C 和 QA/QC")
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

        // MARK: - Rev 4 Startup Metrics, Admission Fence, ColdLLMGate, DeferredContextBox & Lifecycle Coordinator

        // 1. CaptureAdmissionFence + CapturePCMBufferState
        do {
            // 1a. Barrier at admission/enqueue boundary with stalled disposal:
            //     accepted 1,600B buffer is delivered once; post-deactivation callback produces NO enqueue and NO ready report.
            let fence = CaptureAdmissionFence()
            fence.activate(captureGen: 1)

            let enqueueEntered = DispatchSemaphore(value: 0)
            let allowEnqueueFinish = DispatchSemaphore(value: 0)
            let enqueueCount = LockedBox<Int>(0)
            let acceptedCount = LockedBox<Int>(0)
            let deliveredBytes = LockedBox<Int>(0)
            let pcmState = LockedBox<CapturePCMBufferState>(CapturePCMBufferState(chunkByteSize: 3200))
            pcmState.withLock { $0.resetForCapture(captureGen: 1, sessionToken: 42) }

            let metricsForFence = AudioStartupMetricsBox(openStartedAt: 100.0, sampleRate: 16_000, deviceName: "Built-in", transportType: "built-in")
            let reqForFence = AudioStartRequest(openDeadline: 103.0, metricsBox: metricsForFence)
            _ = reqForFence.beginAttempt(attemptID: 1, deviceName: "Built-in", transportType: "built-in")
            _ = reqForFence.markQueueStarted(attemptID: 1, at: 100.01)

            let cb1Done = DispatchSemaphore(value: 0)
            let cb1Accepted = LockedBox<Bool>(false)
            let sample1600 = Data(repeating: 0x11, count: 1600)
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = fence.admitAndEnqueue(
                    captureGen: 1,
                    onEnqueue: {
                        enqueueEntered.signal()
                        allowEnqueueFinish.wait()
                        enqueueCount.withLock { $0 += 1 }
                        let chunks = pcmState.withLock { $0.append(data: sample1600, captureGen: 1, sessionToken: 42) }
                        deliveredBytes.withLock { $0 += chunks.reduce(0) { $0 + $1.count } }
                    },
                    onAccepted: {
                        acceptedCount.withLock { $0 += 1 }
                        _ = reqForFence.observeBuffer(attemptID: 1, sampleCount: 800, firstNonZeroSampleIndex: 0, at: 100.05)
                    }
                )
                cb1Accepted.withLock { $0 = ok }
                cb1Done.signal()
            }

            precondition(enqueueEntered.wait(timeout: .now() + 2.0) == .success)

            let deactivateFinished = LockedBox<Bool>(false)
            let deactivateDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                let removed = fence.deactivate(captureGen: 1)
                precondition(removed)
                deactivateFinished.withLock { $0 = true }
                deactivateDone.signal()
            }

            // Deactivation must wait behind the admitted callback holding admissionLock.
            try await Task.sleep(nanoseconds: 30_000_000)
            precondition(!deactivateFinished.withLock { $0 })

            allowEnqueueFinish.signal()
            precondition(cb1Done.wait(timeout: .now() + 2.0) == .success)
            precondition(deactivateDone.wait(timeout: .now() + 2.0) == .success)
            precondition(cb1Accepted.withLock { $0 })
            precondition(enqueueCount.withLock { $0 } == 1)
            precondition(acceptedCount.withLock { $0 } == 1)

            // Post-deactivation callback must be rejected cleanly with zero enqueue and zero accepted.
            let cb2Accepted = fence.admitAndEnqueue(
                captureGen: 1,
                onEnqueue: { enqueueCount.withLock { $0 += 1 } },
                onAccepted: { acceptedCount.withLock { $0 += 1 } }
            )
            precondition(!cb2Accepted)
            precondition(enqueueCount.withLock { $0 } == 1)
            precondition(acceptedCount.withLock { $0 } == 1)

            // Accepted 1,600B buffer is drained exactly once.
            let drained1 = pcmState.withLock { $0.drain(matchingGen: 1) }
            precondition(drained1?.tail.count == 1600 && drained1?.token == 42)
            precondition(drained1?.tail == sample1600)
            precondition(deliveredBytes.withLock { $0 } == 0)
            precondition(pcmState.withLock { $0.drain(matchingGen: 1) } == nil)

            // Rejected-before-any-callback scenario must produce NO ready report.
            let fenceReject = CaptureAdmissionFence()
            let boxReject = AudioStartupMetricsBox(openStartedAt: 200.0, sampleRate: 16_000)
            let reqReject = AudioStartRequest(openDeadline: 203.0, metricsBox: boxReject)
            _ = reqReject.beginAttempt(attemptID: 1, deviceName: "Test Mic", transportType: "usb")
            _ = reqReject.markQueueStarted(attemptID: 1, at: 200.01)
            fenceReject.activate(captureGen: 9)
            precondition(fenceReject.deactivate(captureGen: 9))
            var rejectedEnqueued = false
            let lateOK = fenceReject.admitAndEnqueue(
                captureGen: 9,
                onEnqueue: { rejectedEnqueued = true },
                onAccepted: {
                    _ = reqReject.observeBuffer(attemptID: 1, sampleCount: 800, firstNonZeroSampleIndex: 0, at: 200.02)
                }
            )
            precondition(!lateOK && !rejectedEnqueued)
            precondition(!reqReject.isSettled && boxReject.snapshot().readyAt == nil && boxReject.snapshot().firstCallbackAt == nil)

            // 1b. Delayed old drain completion after same-sink resume (gen 1 vs gen 2, same sinkID == 7)
            var bufState = CapturePCMBufferState(chunkByteSize: 3200)
            bufState.resetForCapture(captureGen: 1, sessionToken: 7)
            precondition(bufState.append(data: Data(repeating: 0xAA, count: 1600), captureGen: 1, sessionToken: 7).isEmpty)
            // Same sink resumed for gen 2 before gen 1's delayed drain runs.
            bufState.resetForCapture(captureGen: 2, sessionToken: 7)
            let gen2Part1 = Data(repeating: 0xBB, count: 1600)
            let gen2Part2 = Data(repeating: 0xCC, count: 2400)
            precondition(bufState.append(data: gen2Part1, captureGen: 2, sessionToken: 7).isEmpty)
            // Delayed gen 1 append and drain must be ignored completely.
            precondition(bufState.append(data: Data(repeating: 0xDD, count: 1600), captureGen: 1, sessionToken: 7).isEmpty)
            precondition(bufState.drain(matchingGen: 1) == nil)
            // gen 2 emits one 3,200B chunk and retains exact 800B tail.
            let gen2Chunks = bufState.append(data: gen2Part2, captureGen: 2, sessionToken: 7)
            precondition(gen2Chunks.count == 1 && gen2Chunks[0].count == 3200)
            let gen2Tail = bufState.drain(matchingGen: 2)
            precondition(gen2Tail?.token == 7 && gen2Tail?.tail.count == 800)
            precondition(gen2Chunks[0] + gen2Tail!.tail == gen2Part1 + gen2Part2)
            precondition(bufState.drain(matchingGen: 2) == nil)

            // 1c. Concurrent flush join: only one drain wins for matchingGen.
            let sharedBuf = LockedBox<CapturePCMBufferState>(CapturePCMBufferState(chunkByteSize: 3200))
            sharedBuf.withLock {
                $0.resetForCapture(captureGen: 5, sessionToken: 99)
                _ = $0.append(data: Data(repeating: 0x5A, count: 1600), captureGen: 5, sessionToken: 99)
            }
            async let flushA: (tail: Data, token: UInt64)? = Task.detached { sharedBuf.withLock { $0.drain(matchingGen: 5) } }.value
            async let flushB: (tail: Data, token: UInt64)? = Task.detached { sharedBuf.withLock { $0.drain(matchingGen: 5) } }.value
            let (resFlushA, resFlushB) = await (flushA, flushB)
            let nonNilFlushes = [resFlushA, resFlushB].compactMap { $0 }
            precondition(nonNilFlushes.count == 1 && nonNilFlushes[0].tail.count == 1600 && nonNilFlushes[0].token == 99)
        }

        // 2. AudioStartRequest & AudioStartupMetricsBox
        do {
            // 2a. Stable outer handle across UID fallback/retry + stale attempt filtering
            let stableBox = AudioStartupMetricsBox(openStartedAt: 500.0, sampleRate: 16_000)
            let req = AudioStartRequest(openDeadline: 503.0, metricsBox: stableBox)
            precondition(req.metricsBox === stableBox)
            precondition(req.beginAttempt(attemptID: 1, deviceName: "AirPods Pro", transportType: "bluetooth"))
            precondition(req.markQueueStarted(attemptID: 1, at: 500.05) == nil)
            precondition(req.observeBuffer(attemptID: 1, sampleCount: 800, firstNonZeroSampleIndex: nil, at: 500.08) == nil)

            // Fallback to built-in mic (attemptID 2)
            precondition(req.beginAttempt(attemptID: 2, deviceName: "MacBook Pro Mic", transportType: "built-in"))
            // Stale attemptID 1 callbacks/timers/failures must be rejected.
            precondition(req.markQueueStarted(attemptID: 1, at: 500.10) == nil)
            precondition(req.observeBuffer(attemptID: 1, sampleCount: 800, firstNonZeroSampleIndex: 0, at: 500.11) == nil)
            precondition(!req.onReadinessTimeout(attemptID: 1, at: 500.35).won)
            precondition(!req.fail(error: SimulatedCommitError(), attemptID: 1).won)
            precondition(!req.isSettled)

            // Early callback latched before markQueueStarted on attempt 2 (138ms leading zeros = 2,208 samples @ 16kHz)
            precondition(req.observeBuffer(attemptID: 2, sampleCount: 1600, firstNonZeroSampleIndex: nil, at: 500.14) == nil)
            precondition(req.observeBuffer(attemptID: 2, sampleCount: 800, firstNonZeroSampleIndex: 608, at: 500.19) == nil)
            // No continuation registered yet -> settles internally and latches result for registerContinuation.
            precondition(req.markQueueStarted(attemptID: 2, at: 500.20) == nil)
            precondition(req.isSettled)
            let latchedReport = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<AudioCaptureStartReport, Error>) in
                let resume = req.registerContinuation(cont)
                precondition(resume != nil)
                resume?()
            }
            let report = req.settledReport!
            precondition(latchedReport == report)
            precondition(req.metricsBox === stableBox)
            precondition(report.deviceName == "MacBook Pro Mic" && report.transportType == "built-in")
            precondition(report.readyReason == .firstNonZero)
            precondition(report.leadingZeroSamples == 2208)
            precondition(report.totalSamplesObserved == 2400)
            precondition(report.sawNonZero && !report.leadingZeroIncomplete)

            // Flat JSON-safe DictationStartupTelemetry round-trip (138.0ms leading zeros)
            let tel = DictationStartupTelemetry(
                pressAt: 499.95,
                micOpenStartedAt: 500.0,
                captureReport: report,
                axContextMS: 12.34,
                axTimedOut: false,
                hudShownAt: 499.98
            )
            let tDict = tel.toTimingsDict()
            precondition(JSONSerialization.isValidJSONObject(tDict))
            let jsonData = try JSONSerialization.data(withJSONObject: tDict)
            let decoded = try JSONSerialization.jsonObject(with: jsonData) as! [String: Any]
            precondition(decoded["audio_device_name"] as? String == "MacBook Pro Mic")
            precondition(decoded["audio_transport"] as? String == "built-in")
            precondition(decoded["audio_ready_reason"] as? String == "first_nonzero")
            precondition(decoded["leading_zero_samples"] as? Int == 2208)
            precondition(decoded["leading_zero_ms"] as? Double == 138.0)
            precondition(decoded["leading_zero_incomplete"] == nil)
            precondition(decoded["ax_context_ms"] as? Double == 12.3)
            precondition(decoded["ax_timed_out"] == nil)
            precondition(decoded["mic_open_start_ms"] as? Double == 50.0)
            precondition(decoded["hud_show_ms"] as? Double == 30.0)

            // 2b. All-zero at readiness timeout -> .firstCallback + post-readiness updates + leading_zero_incomplete
            let zeroBox = AudioStartupMetricsBox(openStartedAt: 600.0, sampleRate: 16_000)
            let zeroReq = AudioStartRequest(openDeadline: 603.0, metricsBox: zeroBox)
            precondition(zeroReq.beginAttempt(attemptID: 1, deviceName: "USB Mic", transportType: "usb"))
            precondition(zeroReq.markQueueStarted(attemptID: 1, at: 600.02) == nil)
            precondition(zeroReq.observeBuffer(attemptID: 1, sampleCount: 800, firstNonZeroSampleIndex: nil, at: 600.07) == nil)
            let zeroReady = zeroReq.onReadinessTimeout(attemptID: 1, at: 600.27)
            precondition(zeroReady.won && zeroReady.resume == nil)
            precondition(zeroReq.isSettled && zeroReq.settledReport?.readyReason == .firstCallback)
            let snapAt250 = zeroBox.snapshot()
            precondition(snapAt250.readyReason == .firstCallback && snapAt250.leadingZeroIncomplete)
            precondition(snapAt250.leadingZeroSamples == 800 && snapAt250.totalSamplesObserved == 800)
            // Post-readiness updates MUST NOT freeze at 250ms!
            precondition(zeroReq.observeBuffer(attemptID: 1, sampleCount: 800, firstNonZeroSampleIndex: nil, at: 600.32) == nil)
            let snapAllZero = zeroBox.snapshot()
            precondition(snapAllZero.leadingZeroSamples == 1600 && snapAllZero.totalSamplesObserved == 1600 && snapAllZero.leadingZeroIncomplete)
            let partialTel = DictationStartupTelemetry(pressAt: 599.99, micOpenStartedAt: 600.0, captureReport: snapAllZero)
            let partialDict = partialTel.toTimingsDict()
            precondition(JSONSerialization.isValidJSONObject(partialDict))
            precondition(partialDict["leading_zero_incomplete"] as? Bool == true)
            precondition(partialDict["mic_first_nonzero_ms"] == nil)
            precondition(partialDict["ax_context_ms"] == nil && partialDict["hud_show_ms"] == nil)
            // Later non-zero sample clears leadingZeroIncomplete and records firstNonZeroAt.
            precondition(zeroReq.observeBuffer(attemptID: 1, sampleCount: 800, firstNonZeroSampleIndex: 200, at: 600.37) == nil)
            let snapLaterNZ = zeroBox.snapshot()
            precondition(snapLaterNZ.leadingZeroSamples == 1800 && snapLaterNZ.totalSamplesObserved == 2400)
            precondition(snapLaterNZ.sawNonZero && !snapLaterNZ.leadingZeroIncomplete && snapLaterNZ.firstNonZeroAt == 600.37)

            // 2c. Zero callbacks at timeout -> .timeoutNoAudio failure (NEVER signals ready)
            let noAudioBox = AudioStartupMetricsBox(openStartedAt: 700.0, sampleRate: 16_000)
            let noAudioReq = AudioStartRequest(openDeadline: 703.0, metricsBox: noAudioBox)
            precondition(noAudioReq.beginAttempt(attemptID: 1, deviceName: "Dead Mic", transportType: "virtual"))
            precondition(noAudioReq.markQueueStarted(attemptID: 1, at: 700.01) == nil)
            let noAudioTimeout = noAudioReq.onReadinessTimeout(attemptID: 1, at: 700.26)
            precondition(noAudioTimeout.won && noAudioTimeout.resume == nil)
            precondition(noAudioReq.isSettled && noAudioReq.settledReport == nil)
            var noAudioThrew = false
            do {
                _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<AudioCaptureStartReport, Error>) in
                    let resume = noAudioReq.registerContinuation(cont)
                    precondition(resume != nil)
                    resume?()
                }
            } catch {
                noAudioThrew = true
            }
            precondition(noAudioThrew)
            let noAudioSnap = noAudioBox.snapshot()
            precondition(noAudioSnap.readyReason == .timeoutNoAudio && noAudioSnap.readyAt == nil)
            let failTel = DictationStartupTelemetry(
                pressAt: 699.98,
                micOpenStartedAt: 700.0,
                captureReport: noAudioSnap,
                axContextMS: Double.nan,
                axTimedOut: true
            )
            let failDict = failTel.toTimingsDict()
            precondition(JSONSerialization.isValidJSONObject(failDict))
            precondition(failDict["audio_ready_reason"] as? String == "timeout_no_audio")
            precondition(failDict["mic_ready_ms"] == nil)
            precondition(failDict["ax_context_ms"] == nil && failDict["ax_timed_out"] as? Bool == true)

            // 2d. Cancel latched before registerContinuation delivers CancellationError immediately.
            var caughtPreRegCancel = false
            do {
                _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<AudioCaptureStartReport, Error>) in
                    let preCancelReq = AudioStartRequest(openDeadline: 803.0, metricsBox: AudioStartupMetricsBox(openStartedAt: 800.0))
                    _ = preCancelReq.cancel()
                    let resume = preCancelReq.registerContinuation(cont)
                    precondition(resume != nil)
                    resume?()
                }
            } catch is CancellationError {
                caughtPreRegCancel = true
            }
            precondition(caughtPreRegCancel)
        }

        // 3. ColdLLMGate
        do {
            precondition(!ColdLLMGate.modeNeedsLLM("raw"))
            precondition(ColdLLMGate.modeNeedsLLM("clean"))
            precondition(ColdLLMGate.modeNeedsLLM("command"))

            let now0 = CFAbsoluteTimeGetCurrent()
            let manualGate = ColdLLMGate(pressAt: now0, origin: .manual)
            let manualOK = await manualGate.waitUntilColdLLMAllowed(nowFn: { now0 })
            precondition(manualOK)

            // HotkeyPressContext Equatable ignores differing fields properly and compares gate identity
            let ctx1 = HotkeyPressContext(pressedAt: now0, appPID: 123, bundleID: "com.test", appName: "Test", pasteboardChangeCount: 5, origin: .manual, coldLLMGate: manualGate)
            let ctx2 = HotkeyPressContext(pressedAt: now0, appPID: 123, bundleID: "com.test", appName: "Test", pasteboardChangeCount: 5, origin: .manual, coldLLMGate: manualGate)
            let ctx3 = HotkeyPressContext(pressedAt: now0, appPID: 123, bundleID: "com.test", appName: "Test", pasteboardChangeCount: 6, origin: .manual, coldLLMGate: manualGate)
            precondition(ctx1 == ctx2 && ctx1 != ctx3)

            // 3a. 100ms Command tap -> 0 cold launches (cancelled synchronously)
            let cmdTapStart = CFAbsoluteTimeGetCurrent()
            let cmdTapGate = ColdLLMGate(pressAt: cmdTapStart, origin: .commandHotkey)
            let cmdTapWait = Task { await cmdTapGate.waitUntilColdLLMAllowed() }
            try await Task.sleep(nanoseconds: 100_000_000)
            cmdTapGate.cancel()
            let cmdTapResult = await cmdTapWait.value
            precondition(cmdTapResult == false)
            precondition(cmdTapGate.isCancelled && !cmdTapGate.isAllowed)

            // 3b. 200ms Command release -> immediately allowed
            let cmdRelStart = CFAbsoluteTimeGetCurrent()
            let cmdRelGate = ColdLLMGate(pressAt: cmdRelStart, origin: .commandHotkey)
            let cmdRelWait = Task { await cmdRelGate.waitUntilColdLLMAllowed(nowFn: { cmdRelStart + 0.05 }) }
            cmdRelGate.markReleased(at: cmdRelStart + 0.20)
            let cmdRelResult = await cmdRelWait.value
            precondition(cmdRelResult == true)
            precondition(cmdRelGate.isAllowed)

            // 3c. 280ms ordinary release updated synchronously at 280ms (delayed MainActor at 310ms)
            //     stays parked until 280 + 440 = 720ms (deadline check + scaled real wait test).
            let ordStartVirtual: Double = 100.0
            let ordGateVirtual = ColdLLMGate(pressAt: ordStartVirtual, origin: .dictationHotkey)
            precondition(abs(ordGateVirtual.holdColdUntilDeadline - 100.30) < 1e-6)
            ordGateVirtual.markReleased(at: 100.28)
            precondition(abs(ordGateVirtual.holdColdUntilDeadline - 100.72) < 1e-6)
            precondition(!ordGateVirtual.isAllowed)

            // Scaled wall-clock verification of re-evaluated release deadline
            // (maxHold=80ms, maxGap=140ms, jitter=10ms -> initial 90ms; release at ~50ms extends to ~190ms)
            let scaledStart = CFAbsoluteTimeGetCurrent()
            let scaledGate = ColdLLMGate(
                pressAt: scaledStart,
                origin: .dictationHotkey,
                minimumHoldSeconds: 0.016,
                doubleTapMaxHoldSeconds: 0.08,
                doubleTapMaxGapSeconds: 0.14,
                holdJitterSeconds: 0.01
            )
            let scaledWait = Task { () -> (Bool, Double) in
                let ok = await scaledGate.waitUntilColdLLMAllowed()
                return (ok, CFAbsoluteTimeGetCurrent() - scaledStart)
            }
            try await Task.sleep(nanoseconds: 50_000_000) // release at ~50ms (<= 80ms)
            let relAt = CFAbsoluteTimeGetCurrent()
            scaledGate.markReleased(at: relAt)
            let (scaledOK, scaledElapsed) = await scaledWait.value
            precondition(scaledOK)
            precondition(scaledElapsed >= 0.17) // parked past initial 90ms hold deadline until ~190ms

            // 3d. Tap 2 at 419ms after release cancels synchronously -> 0 cold launches
            let tap2Start = CFAbsoluteTimeGetCurrent()
            let tap2Gate = ColdLLMGate(pressAt: tap2Start, origin: .dictationHotkey)
            tap2Gate.markReleased(at: tap2Start + 0.10) // extends deadline to tap2Start + 0.54
            let tap2Wait = Task { await tap2Gate.waitUntilColdLLMAllowed() }
            try await Task.sleep(nanoseconds: 40_000_000)
            // Verify deadline arithmetic matches 419ms < 440ms gap
            precondition(abs(tap2Gate.holdColdUntilDeadline - (tap2Start + 0.54)) < 1e-6)
            tap2Gate.cancel()
            let tap2Result = await tap2Wait.value
            precondition(tap2Result == false)

            // 3e. 200ms ordinary release with no Tap 2 allows after 440ms (deadline == pressAt + 0.64)
            let noTap2Start: Double = 200.0
            let noTap2Gate = ColdLLMGate(pressAt: noTap2Start, origin: .dictationHotkey)
            noTap2Gate.markReleased(at: noTap2Start + 0.20)
            precondition(abs(noTap2Gate.holdColdUntilDeadline - 200.64) < 1e-6)
            let noTap2Result = await noTap2Gate.waitUntilColdLLMAllowed(nowFn: { 200.64 })
            precondition(noTap2Result == true)
        }

        // 4. DeferredContextBox, CancellablePrewarmHandle & DictationLifecycleCoordinator
        do {
            // 4a. Non-joining timeout on barrier-blocked AX task + single cached result
            let axBarrier = RenameBarrier()
            let box = DeferredContextBox(fallbackMode: "clean", defaultContextSummary: "App: Cursor") {
                await axBarrier.enterAndWait()
                return DictationContextSnapshot(
                    contextSummary: "App: Cursor | Window: Late",
                    selectedText: "late selection",
                    effectiveMode: "command",
                    axContextMS: 999.0,
                    axTimedOut: false
                )
            }
            precondition(box.peek() == nil)
            let tResolve = CFAbsoluteTimeGetCurrent()
            let timedSnap = await box.resolve(timeoutSeconds: 0.06)
            let resolveElapsed = CFAbsoluteTimeGetCurrent() - tResolve
            precondition(resolveElapsed < 0.5)
            precondition(timedSnap.axTimedOut && timedSnap.contextSummary == "App: Cursor" && timedSnap.effectiveMode == "clean")
            precondition(box.peek() == timedSnap)

            // Late AX completion must be ignored; cached snapshot remains identical for all consumers.
            axBarrier.release()
            try await Task.sleep(nanoseconds: 30_000_000)
            let secondRead = await box.resolve(timeoutSeconds: 0.06)
            precondition(secondRead == timedSnap)

            // Immediate box for raw / pre-resolved contexts
            let immSnap = DictationContextSnapshot(contextSummary: "App: Notes", selectedText: "", effectiveMode: "raw", axContextMS: 3.2, axTimedOut: false)
            let immBox = DeferredContextBox.immediate(immSnap)
            precondition(immBox.peek() == immSnap)

            // 4b. CancellablePrewarmHandle
            let preHandle = CancellablePrewarmHandle()
            preHandle.cancel()
            precondition(preHandle.isCancelled)
            let preCancelledTask = Task<Void, Never> {}
            precondition(preHandle.attach(preCancelledTask)) // returns true -> already cancelled

            let liveHandle = CancellablePrewarmHandle()
            let cancelledObserved = LockedBox<Bool>(false)
            let liveTask = Task<Void, Never> {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    cancelledObserved.withLock { $0 = true }
                }
            }
            precondition(!liveHandle.attach(liveTask))
            liveHandle.cancel()
            await liveTask.value
            precondition(cancelledObserved.withLock { $0 })

            // 4c. DictationLifecycleCoordinator: ownership, separate auth gates, post-drain byte gating
            var coord = DictationLifecycleCoordinator()
            let d1 = coord.beginDictation()
            precondition(coord.ownsAudio(ownerID: d1.audioOwnerID))
            precondition(coord.authorizeQueueStartSessionCreation(sessionID: d1.sessionID))
            precondition(!coord.authorizeQueueStartSessionCreation(sessionID: d1.sessionID &+ 1))
            precondition(!coord.authorizeCommitLateSessionCreation(sessionID: d1.sessionID, capturedBytes: 4800))

            precondition(coord.markRecording(sessionID: d1.sessionID))
            precondition(coord.authorizeQueueStartSessionCreation(sessionID: d1.sessionID))

            // Transition to committing
            precondition(coord.beginCommit(sessionID: d1.sessionID))
            precondition(!coord.authorizeQueueStartSessionCreation(sessionID: d1.sessionID))
            precondition(!coord.authorizeCommitLateSessionCreation(sessionID: d1.sessionID, capturedBytes: 800))
            precondition(coord.authorizeCommitLateSessionCreation(sessionID: d1.sessionID, capturedBytes: 1600))
            coord.hasSessionStartTask = true
            precondition(!coord.authorizeCommitLateSessionCreation(sessionID: d1.sessionID, capturedBytes: 4800))
            coord.hasSessionStartTask = false
            coord.hasActiveSession = true
            precondition(!coord.authorizeCommitLateSessionCreation(sessionID: d1.sessionID, capturedBytes: 4800))

            // Single-owner sink/stream transfer to long recording
            let l1 = coord.beginLongRecording()
            precondition(l1.sinkID != d1.sinkID && l1.audioOwnerID != d1.audioOwnerID)
            precondition(!coord.ownsAudio(ownerID: d1.audioOwnerID))
            precondition(coord.ownsAudio(ownerID: l1.audioOwnerID))

            // Post-drain byte gating: 0, 800, 1600, 4800, drainTimedOut
            precondition(coord.decidePostDrainAction(capturedBytes: 0, minimumBytes: 1600, drainTimedOut: false, hasSessionOrTask: false) == .abortNoAudio)
            precondition(coord.decidePostDrainAction(capturedBytes: 800, minimumBytes: 1600, drainTimedOut: false, hasSessionOrTask: false) == .abortTooShort)
            precondition(coord.decidePostDrainAction(capturedBytes: 1600, minimumBytes: 1600, drainTimedOut: false, hasSessionOrTask: false) == .commit(needsLateSessionCreation: true))
            precondition(coord.decidePostDrainAction(capturedBytes: 4800, minimumBytes: 1600, drainTimedOut: false, hasSessionOrTask: true) == .commit(needsLateSessionCreation: false))
            precondition(coord.decidePostDrainAction(capturedBytes: 0, minimumBytes: 1600, drainTimedOut: true, hasSessionOrTask: false) == .abortMicBusy)
            precondition(coord.decidePostDrainAction(capturedBytes: 800, minimumBytes: 1600, drainTimedOut: true, hasSessionOrTask: false) == .abortMicBusy)
            precondition(coord.decidePostDrainAction(capturedBytes: 4800, minimumBytes: 1600, drainTimedOut: true, hasSessionOrTask: true) == .commit(needsLateSessionCreation: false))
        }

        // 5. Fix Round 1 Regressions (P1 #1, P1 #3, P1 #4, P1 #5, P2)
        do {
            // 5a. P1 #1: Timeout boundary with a 1,600-byte tail.
            // Normal path pauses right before entering serial pcmQueue while timeout fires;
            // CaptureDrainClaim ensures the single winner on pcmQueue delivers all 1,600 bytes (never 0).
            let testPCMQueue = DispatchQueue(label: "com.sunstick.murm.test.drain-race")
            let tail1600 = Data(repeating: 0x3C, count: 1600)
            let raceBuf = LockedBox<CapturePCMBufferState>(CapturePCMBufferState(chunkByteSize: 3200))
            raceBuf.withLock {
                $0.resetForCapture(captureGen: 11, sessionToken: 3)
                _ = $0.append(data: tail1600, captureGen: 11, sessionToken: 3)
            }
            let claim = CaptureDrainClaim()
            let results = LockedBox<[(data: Data, timedOut: Bool)]>([])
            let normalPausedAtHandoff = DispatchSemaphore(value: 0)
            let releaseNormalHandoff = DispatchSemaphore(value: 0)
            let bothDone = DispatchGroup()

            bothDone.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { bothDone.leave() }
                normalPausedAtHandoff.signal()
                releaseNormalHandoff.wait()
                let wonData = testPCMQueue.sync {
                    claim.claimAndRun {
                        raceBuf.withLock { $0.drain(matchingGen: 11)?.tail ?? Data() }
                    }
                }
                if let d = wonData {
                    results.withLock { $0.append((data: d, timedOut: false)) }
                }
            }

            precondition(normalPausedAtHandoff.wait(timeout: .now() + 2.0) == .success)
            bothDone.enter()
            testPCMQueue.async {
                defer { bothDone.leave() }
                let wonData = claim.claimAndRun {
                    raceBuf.withLock { $0.drain(matchingGen: 11)?.tail ?? Data() }
                }
                if let d = wonData {
                    results.withLock { $0.append((data: d, timedOut: true)) }
                }
            }
            try await Task.sleep(nanoseconds: 20_000_000)
            releaseNormalHandoff.signal()
            precondition(bothDone.wait(timeout: .now() + 2.0) == .success)
            let finalRaceResults = results.withLock { $0 }
            precondition(finalRaceResults.count == 1)
            precondition(finalRaceResults[0].data == tail1600)
            precondition(finalRaceResults[0].data.count == 1600)
            precondition(finalRaceResults[0].timedOut == true)

            // 5b. P1 #3: Generation-tagged teardown guard & sessionToken-fenced stop no-op simulation.
            var genBuf = CapturePCMBufferState(chunkByteSize: 3200)
            genBuf.resetForCapture(captureGen: 1, sessionToken: 1)
            _ = genBuf.append(data: Data(repeating: 0x01, count: 1600), captureGen: 1, sessionToken: 1)
            // gen 2 starts with sessionToken 2 before gen 1 delayed drain arrives.
            genBuf.resetForCapture(captureGen: 2, sessionToken: 2)
            let gen2Data = Data(repeating: 0x02, count: 1600)
            _ = genBuf.append(data: gen2Data, captureGen: 2, sessionToken: 2)
            // Stale gen 1 drain returns nil and leaves gen 2 intact.
            precondition(genBuf.drain(matchingGen: 1) == nil)
            let gen2Drained = genBuf.drain(matchingGen: 2)
            precondition(gen2Drained?.token == 2 && gen2Drained?.tail == gen2Data)

            // 5c. P1 #4: Open timeout atomicity — loses against .waitingForReadiness and .settled(.success),
            //     wins ONLY while .opening.
            let otBox1 = AudioStartupMetricsBox(openStartedAt: 900.0, sampleRate: 16_000)
            let otReq1 = AudioStartRequest(openDeadline: 903.0, metricsBox: otBox1)
            precondition(otReq1.beginAttempt(attemptID: 1, deviceName: "Built-in", transportType: "built-in"))
            precondition(otReq1.markQueueStarted(attemptID: 1, at: 900.02) == nil)
            // Already waitingForReadiness -> open timeout MUST lose (won == false, no invalidation)!
            let openLostWaiting = otReq1.onOpenTimeout()
            precondition(!openLostWaiting.won && openLostWaiting.resume == nil && !otReq1.isSettled)
            // Buffer arrives and settles .success.
            precondition(otReq1.observeBuffer(attemptID: 1, sampleCount: 800, firstNonZeroSampleIndex: 0, at: 900.05) == nil)
            precondition(otReq1.isSettled && otReq1.settledReport?.readyReason == .firstNonZero)
            // Already settled(.success) -> open timeout MUST lose!
            let openLostSettled = otReq1.onOpenTimeout()
            precondition(!openLostSettled.won && openLostSettled.resume == nil && otReq1.settledReport?.readyReason == .firstNonZero)

            // Still .opening -> open timeout MUST win atomically and deliver openTimeoutError.
            let otBox2 = AudioStartupMetricsBox(openStartedAt: 910.0, sampleRate: 16_000)
            let otReq2 = AudioStartRequest(openDeadline: 913.0, metricsBox: otBox2)
            precondition(otReq2.beginAttempt(attemptID: 1, deviceName: "Slow Mic", transportType: "usb"))
            let openWon = otReq2.onOpenTimeout()
            precondition(openWon.won && otReq2.isSettled && otReq2.settledReport == nil)
            // Subsequent markQueueStarted cannot resurrect an open-timed-out request.
            precondition(otReq2.markQueueStarted(attemptID: 1, at: 910.1) == nil)

            // 5d. P1 #5 & P2: Esc cancels ColdLLMGate while AX and ASR are blocked -> 0 cold launches;
            //     DeferredContextBox.cancel() cancels retained resolver task without joining it.
            let escAXBarrier = RenameBarrier()
            let resolverObservedCancel = LockedBox<Bool>(false)
            let coldLaunchCount = LockedBox<Int>(0)
            let escGate = ColdLLMGate(pressAt: CFAbsoluteTimeGetCurrent(), origin: .commandHotkey)
            let escBox = DeferredContextBox(fallbackMode: "clean", defaultContextSummary: "App: Test") {
                await escAXBarrier.enterAndWait()
                if Task.isCancelled {
                    resolverObservedCancel.withLock { $0 = true }
                }
                return DictationContextSnapshot(
                    contextSummary: "App: Test | Window: Late",
                    selectedText: "rewrite me",
                    effectiveMode: "command",
                    axContextMS: 150.0,
                    axTimedOut: false
                )
            }
            let prewarmTask = Task.detached {
                let allowed = await escGate.waitUntilColdLLMAllowed()
                guard allowed, !Task.isCancelled, !escGate.isCancelled else { return }
                let _ = await escBox.resolve(timeoutSeconds: 0.5)
                guard !Task.isCancelled, !escGate.isCancelled else { return }
                coldLaunchCount.withLock { $0 += 1 }
            }
            escBox.start()
            await escAXBarrier.waitUntilEntered()
            // Simulate Esc while both AX and ASR are blocked.
            escGate.cancel()
            escBox.cancel()
            prewarmTask.cancel()
            await prewarmTask.value
            precondition(escGate.isCancelled)
            let afterCancelAllowed = await escGate.waitUntilColdLLMAllowed()
            precondition(!afterCancelAllowed)
            // Release barrier so detached AX finishes and verify it saw Task.isCancelled.
            escAXBarrier.release()
            try await Task.sleep(nanoseconds: 30_000_000)
            precondition(resolverObservedCancel.withLock { $0 })
            precondition(coldLaunchCount.withLock { $0 } == 0)

            try runCaptureRaceChecks()
        }

        try await runWorkerLifecycleAndLeaseChecks()

        print("Pipeline, glossary guard, snippets, metrics, long recording, startup, and worker lifecycle checks passed")
    }
}

private func expect(_ condition: Bool, _ message: String = "", file: StaticString = #fileID, line: UInt = #line) {
    precondition(condition, message, file: file, line: line)
}

private func saveEnvVar(_ name: String) -> String? {
    guard let raw = getenv(name) else { return nil }
    return String(cString: raw)
}

private func restoreEnvVar(_ name: String, _ value: String?) {
    if let value {
        setenv(name, value, 1)
    } else {
        unsetenv(name)
    }
}

private func writeExecutableScript(_ script: String, to url: URL) throws {
    try script.write(to: url, atomically: true, encoding: .utf8)
    let attrs: [FileAttributeKey: Any] = [.posixPermissions: NSNumber(value: 0o755)]
    try FileManager.default.setAttributes(attrs, ofItemAtPath: url.path)
}

private func waitUntilFileExists(_ url: URL, timeoutSeconds: Double = 5.0) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        if FileManager.default.fileExists(atPath: url.path) {
            return true
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return FileManager.default.fileExists(atPath: url.path)
}

private func waitUntil(
    timeoutSeconds: Double = 5.0,
    message: String,
    _ condition: @Sendable () async -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        if await condition() {
            return
        }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    let ok = await condition()
    precondition(ok, "Timed out after \(timeoutSeconds)s: \(message)")
}

private func waitUntilProcessDead(_ pid: Int32, timeoutSeconds: Double = 5.0) async -> Bool {
    guard pid > 0 else { return true }
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        if kill(pid, 0) != 0 {
            return true
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
    }
    return kill(pid, 0) != 0
}

private func readRecordedPIDs(from url: URL) -> [Int32] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return text.split(whereSeparator: \.isNewline).compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
}

private func readJSONLines(from url: URL) -> [[String: Any]] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return text.split(whereSeparator: \.isNewline).compactMap { line in
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj
    }
}

private func makeIsolatedConfig(
    asrModelDir: URL,
    ggufFile: URL,
    asrIdleUnloadS: Double = 0,
    llmIdleUnloadS: Double = 0,
    remoteBaseURL: String = "",
    remoteModel: String = ""
) -> MurmConfig {
    var cfg = MurmConfig()
    cfg.asrModelRepo = asrModelDir.path
    cfg.llmGGUFRepo = "local/fake"
    cfg.llmGGUFFile = ggufFile.path
    cfg.asrIdleUnloadS = asrIdleUnloadS
    cfg.llmIdleUnloadS = llmIdleUnloadS
    cfg.llmAPIBaseURL = remoteBaseURL
    cfg.llmAPIModel = remoteModel
    return cfg
}

private func runWorkerLifecycleAndLeaseChecks() async throws {
    let fm = FileManager.default
    let isolatedHome = fm.temporaryDirectory
        .appendingPathComponent("murm-worker-check-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: isolatedHome, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: isolatedHome) }

    let origMurmHome = saveEnvVar("MURM_HOME")
    let origASRBin = saveEnvVar("MURM_ASR_BINARY")
    let origLlamaBin = saveEnvVar("MURM_LLAMA_BINARY")
    let origASRPIDLog = saveEnvVar("FAKE_ASR_PID_LOG")
    let origASRReadyGate = saveEnvVar("FAKE_ASR_READY_GATE")
    let origASRSpawnedMarker = saveEnvVar("FAKE_ASR_SPAWNED_MARKER")
    let origASRShutdownDelay = saveEnvVar("FAKE_ASR_SHUTDOWN_DELAY_S")
    let origASRTermDelay = saveEnvVar("FAKE_ASR_TERM_DELAY_S")
    let origLLMPIDLog = saveEnvVar("FAKE_LLM_PID_LOG")
    let origLLMSpawnedMarker = saveEnvVar("FAKE_LLM_SPAWNED_MARKER")
    let origLLMHealthGate = saveEnvVar("FAKE_LLM_HEALTH_GATE")
    let origLLMCapture = saveEnvVar("FAKE_LLM_CAPTURE_FILE")
    let origLLMCompletionGate = saveEnvVar("FAKE_LLM_COMPLETION_GATE")
    let origLLMCompletionEntered = saveEnvVar("FAKE_LLM_COMPLETION_ENTERED")
    let origLLMFailOnCall = saveEnvVar("FAKE_LLM_FAIL_ON_CALL")
    let origLLMCallCounter = saveEnvVar("FAKE_LLM_CALL_COUNTER")
    let origLLMTermDelay = saveEnvVar("FAKE_LLM_TERM_DELAY_S")
    defer {
        restoreEnvVar("MURM_HOME", origMurmHome)
        restoreEnvVar("MURM_ASR_BINARY", origASRBin)
        restoreEnvVar("MURM_LLAMA_BINARY", origLlamaBin)
        restoreEnvVar("FAKE_ASR_PID_LOG", origASRPIDLog)
        restoreEnvVar("FAKE_ASR_READY_GATE", origASRReadyGate)
        restoreEnvVar("FAKE_ASR_SPAWNED_MARKER", origASRSpawnedMarker)
        restoreEnvVar("FAKE_ASR_SHUTDOWN_DELAY_S", origASRShutdownDelay)
        restoreEnvVar("FAKE_ASR_TERM_DELAY_S", origASRTermDelay)
        restoreEnvVar("FAKE_LLM_PID_LOG", origLLMPIDLog)
        restoreEnvVar("FAKE_LLM_SPAWNED_MARKER", origLLMSpawnedMarker)
        restoreEnvVar("FAKE_LLM_HEALTH_GATE", origLLMHealthGate)
        restoreEnvVar("FAKE_LLM_CAPTURE_FILE", origLLMCapture)
        restoreEnvVar("FAKE_LLM_COMPLETION_GATE", origLLMCompletionGate)
        restoreEnvVar("FAKE_LLM_COMPLETION_ENTERED", origLLMCompletionEntered)
        restoreEnvVar("FAKE_LLM_FAIL_ON_CALL", origLLMFailOnCall)
        restoreEnvVar("FAKE_LLM_CALL_COUNTER", origLLMCallCounter)
        restoreEnvVar("FAKE_LLM_TERM_DELAY_S", origLLMTermDelay)
    }

    setenv("MURM_HOME", isolatedHome.path, 1)
    precondition(MurmConfig.murmHome.path == isolatedHome.path, "MURM_HOME isolation failed")
    precondition(MurmConfig.dbURL.path.hasPrefix(isolatedHome.path), "DB isolation failed")

    // Temporary local ASR model directory & GGUF file (zero network access).
    let fakeASRModelDir = isolatedHome.appendingPathComponent("models/fake-asr", isDirectory: true)
    let fakeGGUFDir = isolatedHome.appendingPathComponent("models/gguf", isDirectory: true)
    try fm.createDirectory(at: fakeASRModelDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: fakeGGUFDir, withIntermediateDirectories: true)
    let fakeGGUF1 = fakeGGUFDir.appendingPathComponent("fake-1.gguf")
    let fakeGGUF2 = fakeGGUFDir.appendingPathComponent("fake-2.gguf")
    try Data("fake-gguf-1".utf8).write(to: fakeGGUF1)
    try Data("fake-gguf-2".utf8).write(to: fakeGGUF2)

    let fakeASRScript = isolatedHome.appendingPathComponent("fake_asr.py")
    try writeExecutableScript(#"""
    #!/usr/bin/env python3
    import http.server, json, os, signal, sys, threading, time

    stop_event = threading.Event()

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            if length > 0:
                self.rfile.read(length)
            body = json.dumps({"text": "测试语音输入结果"}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, fmt, *args):
            return

    def handle_sigterm(signum, frame):
        stop_event.set()
        delay = float(os.environ.get("FAKE_ASR_TERM_DELAY_S", "0"))
        if delay > 0:
            time.sleep(delay)
        os._exit(0)

    signal.signal(signal.SIGTERM, handle_sigterm)

    pid_log = os.environ.get("FAKE_ASR_PID_LOG")
    if pid_log:
        with open(pid_log, "a", encoding="utf-8") as f:
            f.write(f"{os.getpid()}\n")

    spawned_marker = os.environ.get("FAKE_ASR_SPAWNED_MARKER")
    if spawned_marker:
        with open(spawned_marker, "w", encoding="utf-8") as f:
            f.write(f"{os.getpid()}\n")

    ready_gate = os.environ.get("FAKE_ASR_READY_GATE")
    if ready_gate:
        while not os.path.exists(ready_gate) and not stop_event.is_set():
            time.sleep(0.02)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    t = threading.Thread(target=server.serve_forever, daemon=True)
    t.start()

    ready = {
        "event": "ready",
        "host": "127.0.0.1",
        "port": port,
        "server_pid": os.getpid(),
        "model_name": "fake-asr",
        "startup_s": 0.01,
    }
    sys.stdout.write(json.dumps(ready) + "\n")
    sys.stdout.flush()

    shutdown_delay = float(os.environ.get("FAKE_ASR_SHUTDOWN_DELAY_S", "0"))
    for line in sys.stdin:
        if "shutdown" in line:
            if shutdown_delay > 0:
                time.sleep(shutdown_delay)
            break

    server.shutdown()
    """#, to: fakeASRScript)

    let fakeLLMScript = isolatedHome.appendingPathComponent("fake_llm.py")
    try writeExecutableScript(#"""
    #!/usr/bin/env python3
    import http.server, json, os, signal, sys, threading, time

    port = 0
    args = sys.argv[1:]
    for i, a in enumerate(args):
        if a == "--port" and i + 1 < len(args):
            port = int(args[i + 1])

    def handle_sigterm(signum, frame):
        delay = float(os.environ.get("FAKE_LLM_TERM_DELAY_S", "0"))
        if delay > 0:
            time.sleep(delay)
        os._exit(0)

    signal.signal(signal.SIGTERM, handle_sigterm)

    pid_log = os.environ.get("FAKE_LLM_PID_LOG")
    if pid_log:
        with open(pid_log, "a", encoding="utf-8") as f:
            f.write(f"{os.getpid()}\n")

    spawned_marker = os.environ.get("FAKE_LLM_SPAWNED_MARKER")
    if spawned_marker:
        with open(spawned_marker, "w", encoding="utf-8") as f:
            f.write(f"{os.getpid()}\n")

    call_lock = threading.Lock()
    call_count = 0

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path.startswith("/health"):
                health_gate = os.environ.get("FAKE_LLM_HEALTH_GATE")
                if health_gate and not os.path.exists(health_gate):
                    self.send_response(503)
                    self.end_headers()
                    return
                body = b'{"status":"ok"}'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            self.send_response(404)
            self.end_headers()

        def do_POST(self):
            global call_count
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            capture = os.environ.get("FAKE_LLM_CAPTURE_FILE")
            if capture:
                with call_lock:
                    with open(capture, "a", encoding="utf-8") as f:
                        f.write(raw.decode("utf-8") + "\n")

            with call_lock:
                call_count += 1
                idx = call_count
                counter_file = os.environ.get("FAKE_LLM_CALL_COUNTER")
                if counter_file:
                    with open(counter_file, "w", encoding="utf-8") as f:
                        f.write(str(idx))

            fail_on = os.environ.get("FAKE_LLM_FAIL_ON_CALL")
            if fail_on and str(idx) == fail_on:
                body = b'{"error":"simulated failure"}'
                self.send_response(500)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            comp_gate = os.environ.get("FAKE_LLM_COMPLETION_GATE")
            if comp_gate:
                entered = os.environ.get("FAKE_LLM_COMPLETION_ENTERED")
                if entered:
                    with open(entered, "w", encoding="utf-8") as f:
                        f.write(f"{idx}\n")
                while not os.path.exists(comp_gate):
                    time.sleep(0.02)

            resp = {
                "choices": [{"message": {"content": "清理后的文本。"}}],
                "timings": {"prompt_ms": 5.0, "predicted_per_second": 50.0, "cache_n": 128},
            }
            body = json.dumps(resp).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, fmt, *args):
            return

    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    port_file = os.environ.get("FAKE_LLM_READY_PORT_FILE")
    if port_file:
        with open(port_file, "w", encoding="utf-8") as f:
            f.write(str(server.server_address[1]))
    server.serve_forever()
    """#, to: fakeLLMScript)

    setenv("MURM_ASR_BINARY", fakeASRScript.path, 1)
    setenv("MURM_LLAMA_BINARY", fakeLLMScript.path, 1)

    // Clear per-scenario env vars helper
    let clearScenarioEnv = {
        unsetenv("FAKE_ASR_PID_LOG")
        unsetenv("FAKE_ASR_READY_GATE")
        unsetenv("FAKE_ASR_SPAWNED_MARKER")
        unsetenv("FAKE_ASR_SHUTDOWN_DELAY_S")
        unsetenv("FAKE_ASR_TERM_DELAY_S")
        unsetenv("FAKE_LLM_PID_LOG")
        unsetenv("FAKE_LLM_SPAWNED_MARKER")
        unsetenv("FAKE_LLM_HEALTH_GATE")
        unsetenv("FAKE_LLM_CAPTURE_FILE")
        unsetenv("FAKE_LLM_COMPLETION_GATE")
        unsetenv("FAKE_LLM_COMPLETION_ENTERED")
        unsetenv("FAKE_LLM_FAIL_ON_CALL")
        unsetenv("FAKE_LLM_CALL_COUNTER")
        unsetenv("FAKE_LLM_READY_PORT_FILE")
        unsetenv("FAKE_LLM_TERM_DELAY_S")
    }

    // 1. id_slot verification (local sends id_slot=0 and NOT slot_id; remote sends neither)
    do {
        clearScenarioEnv()
        let localCapture = isolatedHome.appendingPathComponent("local_llm_capture.jsonl")
        setenv("FAKE_LLM_CAPTURE_FILE", localCapture.path, 1)
        let localCfg = makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1)
        let localLLM = NativeLLMService(config: localCfg, modelStore: HFModelStore())
        let localRes = try await localLLM.cleanup(rawText: "你好世界", terms: ["Murm"])
        precondition(!localRes.cleanText.isEmpty)
        let localBodies = readJSONLines(from: localCapture)
        precondition(localBodies.count == 1)
        precondition(localBodies[0]["id_slot"] as? Int == 0, "Expected id_slot=0 for local llama-server")
        precondition(localBodies[0]["slot_id"] == nil, "Local llama-server payload must not send slot_id")
        precondition(localBodies[0]["cache_prompt"] as? Bool == true)
        await localLLM.stop()

        // Remote OpenAI-compatible stub server
        clearScenarioEnv()
        let remoteCapture = isolatedHome.appendingPathComponent("remote_llm_capture.jsonl")
        let remotePortFile = isolatedHome.appendingPathComponent("remote_port.txt")
        let remoteProc = Process()
        remoteProc.executableURL = fakeLLMScript
        remoteProc.arguments = ["--port", "0"]
        var remoteEnv = ProcessInfo.processInfo.environment
        remoteEnv["FAKE_LLM_CAPTURE_FILE"] = remoteCapture.path
        remoteEnv["FAKE_LLM_READY_PORT_FILE"] = remotePortFile.path
        remoteProc.environment = remoteEnv
        try remoteProc.run()
        defer {
            if remoteProc.isRunning { remoteProc.terminate() }
            remoteProc.waitUntilExit()
        }
        expect(await waitUntilFileExists(remotePortFile))
        let remotePort = try String(contentsOf: remotePortFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteCfg = makeIsolatedConfig(
            asrModelDir: fakeASRModelDir,
            ggufFile: fakeGGUF1,
            remoteBaseURL: "http://127.0.0.1:\(remotePort)/v1",
            remoteModel: "stub-remote"
        )
        let remoteLLM = NativeLLMService(config: remoteCfg, modelStore: HFModelStore())
        let remoteRes = try await remoteLLM.cleanup(rawText: "你好世界", terms: ["Murm"])
        precondition(!remoteRes.cleanText.isEmpty)
        let remoteBodies = readJSONLines(from: remoteCapture)
        precondition(remoteBodies.count == 1)
        precondition(remoteBodies[0]["id_slot"] == nil, "Remote API must not receive id_slot")
        precondition(remoteBodies[0]["slot_id"] == nil, "Remote API must not receive slot_id")
        precondition(remoteBodies[0]["cache_prompt"] == nil, "Remote API must not receive cache_prompt")
        precondition(remoteBodies[0]["model"] as? String == "stub-remote")
        await remoteLLM.stop()
        print("Worker checks: 1/4 id_slot verified")
    }

    // 2. Watchdog behavior & stopIfIdle(olderThan:)
    do {
        clearScenarioEnv()
        let engDisabled = NativeEngine(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1, asrIdleUnloadS: 0, llmIdleUnloadS: 0))
        precondition(!engDisabled.hasWatchdogTask, "Watchdog must be skipped when both timers are 0")
        await engDisabled.shutdown()

        let engRemoteOnly = NativeEngine(config: makeIsolatedConfig(
            asrModelDir: fakeASRModelDir,
            ggufFile: fakeGGUF1,
            asrIdleUnloadS: 0,
            llmIdleUnloadS: 30,
            remoteBaseURL: "http://127.0.0.1:9/v1",
            remoteModel: "stub"
        ))
        precondition(!engRemoteOnly.hasWatchdogTask, "Watchdog must be skipped when only remote LLM timer is positive")
        await engRemoteOnly.shutdown()

        let engASRWatchdog = NativeEngine(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1, asrIdleUnloadS: 30, llmIdleUnloadS: 0))
        precondition(engASRWatchdog.hasWatchdogTask, "Watchdog must start when ASR timer is positive")
        await engASRWatchdog.shutdown()

        let engLLMWatchdog = NativeEngine(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1, asrIdleUnloadS: 0, llmIdleUnloadS: 30))
        precondition(engLLMWatchdog.hasWatchdogTask, "Watchdog must start when local LLM timer is positive")
        let asr = engLLMWatchdog.debugASR
        let llm = engLLMWatchdog.debugLLM
        _ = try await asr.ensureStarted()
        try await llm.ensureStarted()
        await asr.debugSetLastUsedAt(Date(timeIntervalSinceNow: -3600))
        await llm.debugSetLastUsedAt(Date(timeIntervalSinceNow: -3600))
        await asr.stopIfIdle(olderThan: 0)
        await llm.stopIfIdle(olderThan: 0)
        let asrStillUp = await asr.isRunning
        let llmStillUp = await llm.isRunning
        expect(asrStillUp && llmStillUp, "stopIfIdle(0) must be a no-op")
        await asr.stopIfIdle(olderThan: 1.0)
        await llm.stopIfIdle(olderThan: 1.0)
        let asrStopped = !(await asr.isRunning)
        let llmStopped = !(await llm.isRunning)
        expect(asrStopped && llmStopped, "stopIfIdle(positive) must stop idle workers")
        await engLLMWatchdog.shutdown()
        print("Worker checks: 2/4 watchdog and stopIfIdle verified")
    }

    // 3. Stop/start serialization, single-owner teardown & cancellation races
    do {
        // 3a. ASR: duplicate stop() coalescing + rapid stop()->ensureStarted() replacement
        clearScenarioEnv()
        let asrPIDLog = isolatedHome.appendingPathComponent("asr_pids.log")
        setenv("FAKE_ASR_PID_LOG", asrPIDLog.path, 1)
        setenv("FAKE_ASR_SHUTDOWN_DELAY_S", "0.25", 1)
        let asr = NativeASRSupervisor(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1), modelStore: HFModelStore())
        let ep1 = try await asr.ensureStarted()
        precondition(kill(ep1.pid, 0) == 0)
        async let stop1: Void = asr.stop()
        async let stop2: Void = asr.stop()
        try await Task.sleep(nanoseconds: 50_000_000)
        expect(!(await asr.isRunning), "ASR must report not running while stopping")
        let stoppingState = await asr.status().state
        expect(stoppingState == "cold", "ASR status must report cold while stopping")
        let restartTask = Task { try await asr.ensureStarted() }
        await stop1
        await stop2
        let ep2 = try await restartTask.value
        precondition(ep2.pid != ep1.pid, "Restarted ASR must have a fresh PID")
        expect(await waitUntilProcessDead(ep1.pid), "Old ASR process must exit")
        precondition(kill(ep2.pid, 0) == 0, "Replacement ASR process must be live")
        await asr.stop()
        expect(await waitUntilProcessDead(ep2.pid))

        // 3b. ASR: stop() racing with in-flight launch & joined waiter -> both throw CancellationError
        clearScenarioEnv()
        let asrGate = isolatedHome.appendingPathComponent("asr_ready.gate")
        let asrSpawned = isolatedHome.appendingPathComponent("asr_spawned.marker")
        let asrRaceLog = isolatedHome.appendingPathComponent("asr_race_pids.log")
        setenv("FAKE_ASR_READY_GATE", asrGate.path, 1)
        setenv("FAKE_ASR_SPAWNED_MARKER", asrSpawned.path, 1)
        setenv("FAKE_ASR_PID_LOG", asrRaceLog.path, 1)
        let raceASR = NativeASRSupervisor(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1), modelStore: HFModelStore())
        let w1 = Task { try await raceASR.ensureStarted() }
        expect(await waitUntilFileExists(asrSpawned))
        let w2 = Task { try await raceASR.ensureStarted() }
        await waitUntil(message: "ASR startWaiterCount == 2") {
            await raceASR.startWaiterCount >= 2
        }
        await raceASR.stop()
        var w1Cancelled = false
        var w2Cancelled = false
        do { _ = try await w1.value } catch is CancellationError { w1Cancelled = true }
        do { _ = try await w2.value } catch is CancellationError { w2Cancelled = true }
        precondition(w1Cancelled && w2Cancelled, "Waiters superseded by stop() must throw CancellationError")
        expect(!(await raceASR.isRunning))
        for pid in readRecordedPIDs(from: asrRaceLog) {
            expect(await waitUntilProcessDead(pid), "ASR race child PID \(pid) leaked")
        }

        // 3c. ASR: cancelling sole waiter atomically retires launch into stopTask; immediate retry (NO stop()) succeeds
        clearScenarioEnv()
        try? fm.removeItem(at: asrGate)
        try? fm.removeItem(at: asrSpawned)
        try? fm.removeItem(at: asrRaceLog)
        setenv("FAKE_ASR_READY_GATE", asrGate.path, 1)
        setenv("FAKE_ASR_SPAWNED_MARKER", asrSpawned.path, 1)
        setenv("FAKE_ASR_PID_LOG", asrRaceLog.path, 1)
        setenv("FAKE_ASR_TERM_DELAY_S", "0.35", 1)
        let cancelledStart = Task { try await raceASR.ensureStarted() }
        expect(await waitUntilFileExists(asrSpawned))
        let oldASRPIDs = readRecordedPIDs(from: asrRaceLog)
        precondition(oldASRPIDs.count == 1)
        cancelledStart.cancel()
        var cancelCaught = false
        do { _ = try await cancelledStart.value } catch is CancellationError { cancelCaught = true }
        precondition(cancelCaught)
        // Release gate so the fresh retry can become ready without calling stop() in between.
        try await Task.sleep(nanoseconds: 50_000_000)
        try Data("go".utf8).write(to: asrGate)
        let retryEP = try await raceASR.ensureStarted()
        precondition(!oldASRPIDs.contains(retryEP.pid), "Retry after sole-waiter cancel must spawn fresh ASR PID")
        expect(kill(retryEP.pid, 0) == 0, "Retry ASR process must be live")
        for pid in oldASRPIDs {
            expect(await waitUntilProcessDead(pid), "Cancelled ASR child PID \(pid) leaked")
        }
        await raceASR.stop()
        expect(await waitUntilProcessDead(retryEP.pid))

        // 3d. LLM: stop() coalescing + rapid stop()->ensureStarted() replacement (wrapper + child exit)
        clearScenarioEnv()
        let llmPIDLog = isolatedHome.appendingPathComponent("llm_pids.log")
        setenv("FAKE_LLM_PID_LOG", llmPIDLog.path, 1)
        let llm = NativeLLMService(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1), modelStore: HFModelStore())
        try await llm.ensureStarted()
        let pids1 = await llm.currentPIDs
        precondition(pids1.supervisor > 0 && pids1.child > 0)
        precondition(kill(pids1.child, 0) == 0)
        async let lStop1: Void = llm.stop()
        async let lStop2: Void = llm.stop()
        await waitUntil(message: "LLM transitions to not running during stop()") {
            !(await llm.isRunning)
        }
        let lRestart = Task { try await llm.ensureStarted() }
        await lStop1
        await lStop2
        try await lRestart.value
        let pids2 = await llm.currentPIDs
        precondition(pids2.child > 0 && pids2.child != pids1.child)
        expect(await waitUntilProcessDead(pids1.supervisor))
        expect(await waitUntilProcessDead(pids1.child))
        await llm.stop()
        expect(await waitUntilProcessDead(pids2.supervisor))
        expect(await waitUntilProcessDead(pids2.child))

        // 3e. LLM: stop() racing with launch during readChildPID / /health gate with joined waiter
        clearScenarioEnv()
        let llmHealthGate = isolatedHome.appendingPathComponent("llm_health.gate")
        let llmSpawned = isolatedHome.appendingPathComponent("llm_spawned.marker")
        let llmRaceLog = isolatedHome.appendingPathComponent("llm_race_pids.log")
        setenv("FAKE_LLM_HEALTH_GATE", llmHealthGate.path, 1)
        setenv("FAKE_LLM_SPAWNED_MARKER", llmSpawned.path, 1)
        setenv("FAKE_LLM_PID_LOG", llmRaceLog.path, 1)
        let raceLLM = NativeLLMService(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1), modelStore: HFModelStore())
        let lw1 = Task { try await raceLLM.ensureStarted() }
        expect(await waitUntilFileExists(llmSpawned))
        let lw2 = Task { try await raceLLM.ensureStarted() }
        await waitUntil(message: "LLM startWaiterCount == 2") {
            await raceLLM.startWaiterCount >= 2
        }
        await raceLLM.stop()
        var lw1Cancelled = false
        var lw2Cancelled = false
        do { try await lw1.value } catch is CancellationError { lw1Cancelled = true }
        do { try await lw2.value } catch is CancellationError { lw2Cancelled = true }
        precondition(lw1Cancelled && lw2Cancelled, "LLM waiters superseded by stop() must throw CancellationError")
        expect(!(await raceLLM.isRunning))
        for pid in readRecordedPIDs(from: llmRaceLog) {
            expect(await waitUntilProcessDead(pid), "LLM race child PID \(pid) leaked")
        }

        // 3e-2. LLM: cancelling sole waiter retires launch into stopTask; immediate direct + post-gate retry (NO stop()) succeeds
        for useColdGate in [false, true] {
            clearScenarioEnv()
            try? fm.removeItem(at: llmHealthGate)
            try? fm.removeItem(at: llmSpawned)
            try? fm.removeItem(at: llmRaceLog)
            setenv("FAKE_LLM_HEALTH_GATE", llmHealthGate.path, 1)
            setenv("FAKE_LLM_SPAWNED_MARKER", llmSpawned.path, 1)
            setenv("FAKE_LLM_PID_LOG", llmRaceLog.path, 1)
            setenv("FAKE_LLM_TERM_DELAY_S", "0.35", 1)
            let retryLLM = NativeLLMService(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1), modelStore: HFModelStore())
            let cancelledLLM = Task { try await retryLLM.ensureStarted() }
            expect(await waitUntilFileExists(llmSpawned))
            let oldLLMPIDs = readRecordedPIDs(from: llmRaceLog)
            precondition(oldLLMPIDs.count == 1)
            cancelledLLM.cancel()
            var llmCancelCaught = false
            do { try await cancelledLLM.value } catch is CancellationError { llmCancelCaught = true }
            precondition(llmCancelCaught)
            try await Task.sleep(nanoseconds: 50_000_000)
            try Data("go".utf8).write(to: llmHealthGate)
            if useColdGate {
                let now = CFAbsoluteTimeGetCurrent()
                let gate = ColdLLMGate(pressAt: now, origin: .commandHotkey)
                gate.markReleased(at: now + 0.2)
                try await retryLLM.ensureStarted(coldStartGate: gate)
            } else {
                try await retryLLM.ensureStarted()
            }
            let newPIDs = await retryLLM.currentPIDs
            precondition(newPIDs.child > 0 && !oldLLMPIDs.contains(newPIDs.child), "Retry after sole-waiter LLM cancel must spawn fresh child")
            expect(kill(newPIDs.child, 0) == 0, "Retry LLM child must be live")
            for pid in oldLLMPIDs {
                expect(await waitUntilProcessDead(pid), "Cancelled LLM child PID \(pid) leaked (useColdGate=\(useColdGate))")
            }
            await retryLLM.stop()
            expect(await waitUntilProcessDead(newPIDs.supervisor))
            expect(await waitUntilProcessDead(newPIDs.child))
        }

        // 3e-3. P1 #1: exact NativeLLMService.supervisorScript barrier between child fork and PID write
        do {
            let marker = "printf '%s\\n' \"$child\" || true"
            precondition(NativeLLMService.supervisorScript.contains(marker), "supervisorScript printf marker missing")
            let barrier = isolatedHome.appendingPathComponent("sup_pid.barrier")
            let childPIDFile = isolatedHome.appendingPathComponent("sup_child.pid")
            let dummyChild = isolatedHome.appendingPathComponent("sup_dummy.sh")
            try writeExecutableScript(
                "#!/bin/sh\necho $$ > '\(childPIDFile.path)'\nexec sleep 30\n",
                to: dummyChild
            )
            let instrumented = NativeLLMService.supervisorScript.replacingOccurrences(
                of: marker,
                with: "while [ ! -f '\(barrier.path)' ]; do sleep 0.01; done\n\(marker)"
            )

            // Case A: stdout closes before printf -> wrapper ignores SIGPIPE and stdin EOF watchdog kills child
            let inA = Pipe()
            let outA = Pipe()
            let procA = Process()
            procA.executableURL = URL(fileURLWithPath: "/bin/sh")
            procA.arguments = ["-c", instrumented, "murm-llama-supervisor", dummyChild.path]
            procA.standardInput = inA
            procA.standardOutput = outA
            procA.standardError = Pipe()
            try procA.run()
            expect(await waitUntilFileExists(childPIDFile), "Supervisor child PID file must appear")
            let childPIDA = Int32((try String(contentsOf: childPIDFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            precondition(childPIDA > 0 && kill(childPIDA, 0) == 0)
            try? outA.fileHandleForReading.close()
            try Data("go".utf8).write(to: barrier)
            try await Task.sleep(nanoseconds: 150_000_000)
            precondition(procA.isRunning, "Wrapper must survive closed stdout (SIGPIPE ignored), got status \(procA.terminationStatus)")
            try? inA.fileHandleForWriting.close()
            expect(await waitUntilProcessDead(procA.processIdentifier), "Wrapper must exit after stdin EOF")
            expect(await waitUntilProcessDead(childPIDA), "Child must not be orphaned after early stdout close + stdin EOF")
            precondition(procA.terminationStatus != 141 && procA.terminationReason != .uncaughtSignal, "Wrapper must not die from SIGPIPE")

            // Case B: stdout closes AND SIGTERM arrives mid-handshake -> trap kills child
            try? fm.removeItem(at: barrier)
            try? fm.removeItem(at: childPIDFile)
            let inB = Pipe()
            let outB = Pipe()
            let procB = Process()
            procB.executableURL = URL(fileURLWithPath: "/bin/sh")
            procB.arguments = ["-c", instrumented, "murm-llama-supervisor", dummyChild.path]
            procB.standardInput = inB
            procB.standardOutput = outB
            procB.standardError = Pipe()
            try procB.run()
            expect(await waitUntilFileExists(childPIDFile), "Supervisor child PID file B must appear")
            let childPIDB = Int32((try String(contentsOf: childPIDFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            precondition(childPIDB > 0 && kill(childPIDB, 0) == 0)
            try? outB.fileHandleForReading.close()
            procB.terminate()
            try Data("go".utf8).write(to: barrier)
            expect(await waitUntilProcessDead(procB.processIdentifier), "Wrapper B must exit after SIGTERM")
            expect(await waitUntilProcessDead(childPIDB), "Child B must not be orphaned on mid-handshake SIGTERM")
            try? inB.fileHandleForWriting.close()

            // Case C: signal the wrapper after fork but before it records $!. The dummy
            // logs its own PID first so this assertion does not depend on wrapper stdout.
            try fm.removeItem(at: childPIDFile)
            let assignment = "child=$!"
            precondition(NativeLLMService.supervisorScript.contains(assignment))
            let beforeAssignment = NativeLLMService.supervisorScript.replacingOccurrences(
                of: assignment,
                with: """
                tries=0
                while [ ! -s '\(childPIDFile.path)' ] && [ "$tries" -lt 200 ]; do
                    sleep 0.01
                    tries=$((tries + 1))
                done
                kill -TERM $$
                \(assignment)
                """
            )
            let inC = Pipe()
            let procC = Process()
            procC.executableURL = URL(fileURLWithPath: "/bin/sh")
            procC.arguments = ["-c", beforeAssignment, "murm-llama-supervisor", dummyChild.path]
            procC.standardInput = inC
            procC.standardOutput = FileHandle.nullDevice
            try procC.run()
            expect(await waitUntilProcessDead(procC.processIdentifier), "Wrapper C must exit after pre-assignment TERM")
            procC.waitUntilExit()
            precondition(procC.terminationReason == .exit && procC.terminationStatus == 143)
            let childPIDC = try String(contentsOf: childPIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let pid = Int32(childPIDC), pid > 0 else { preconditionFailure("Missing dummy PID") }
            expect(await waitUntilProcessDead(pid), "Child C must not be orphaned by TERM before child=$!")
            try? inC.fileHandleForWriting.close()
        }

        // 3e-4. P1 #4: stop() and stop+replace during warmPrefix must throw CancellationError
        for replaceDuringWarm in [false, true] {
            clearScenarioEnv()
            let warmGate = isolatedHome.appendingPathComponent("warm_prefix.gate")
            let warmEntered = isolatedHome.appendingPathComponent("warm_prefix.entered")
            try? fm.removeItem(at: warmGate)
            try? fm.removeItem(at: warmEntered)
            setenv("FAKE_LLM_COMPLETION_GATE", warmGate.path, 1)
            setenv("FAKE_LLM_COMPLETION_ENTERED", warmEntered.path, 1)
            let warmLLM = NativeLLMService(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1), modelStore: HFModelStore())
            let warmStart = Task { try await warmLLM.ensureStarted(warmTerms: ["Murm"]) }
            expect(await waitUntilFileExists(warmEntered), "warmPrefix request must enter server")
            await waitUntil(message: "warmPrefix inFlightCount == 1") {
                await warmLLM.inFlightCount == 1
            }
            await warmLLM.stop()
            var replacementPID: Int32 = 0
            if replaceDuringWarm {
                try await warmLLM.ensureStarted()
                replacementPID = await warmLLM.currentPIDs.child
                precondition(replacementPID > 0 && kill(replacementPID, 0) == 0)
            }
            try Data("go".utf8).write(to: warmGate)
            var warmCancelled = false
            do { try await warmStart.value } catch is CancellationError { warmCancelled = true }
            precondition(warmCancelled, "ensureStarted(warmTerms:) must throw CancellationError when stopped/replaced during warmPrefix (replace=\(replaceDuringWarm))")
            if replaceDuringWarm {
                expect(await warmLLM.isRunning, "Replacement server must remain running")
                let currentChild = await warmLLM.currentPIDs.child
                precondition(currentChild == replacementPID)
                await warmLLM.stop()
                expect(await waitUntilProcessDead(replacementPID))
            } else {
                expect(!(await warmLLM.isRunning), "Server must remain stopped")
            }
        }

        // 3e-5. P1 #4: delayed successful waiter resumption (pre-gate and post-gate) after stop() and stop+replace
        for replaceBeforeResume in [false, true] {
            clearScenarioEnv()
            try? fm.removeItem(at: llmHealthGate)
            try? fm.removeItem(at: llmSpawned)
            setenv("FAKE_LLM_HEALTH_GATE", llmHealthGate.path, 1)
            setenv("FAKE_LLM_SPAWNED_MARKER", llmSpawned.path, 1)
            let delayLLM = NativeLLMService(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1), modelStore: HFModelStore())
            let enteredCount = OSAllocatedUnfairLock(initialState: 0)
            let releaseLock = OSAllocatedUnfairLock<State>(initialState: State())
            struct State {
                var released = false
                var waiters: [CheckedContinuation<Void, Never>] = []
            }
            await delayLLM.debugSetOnWaiterResumed {
                enteredCount.withLock { $0 += 1 }
                await withCheckedContinuation { cont in
                    let wait = releaseLock.withLock { s -> Bool in
                        if s.released { return false }
                        s.waiters.append(cont)
                        return true
                    }
                    if !wait { cont.resume() }
                }
            }
            let launcher = Task { try await delayLLM.ensureStarted() }
            expect(await waitUntilFileExists(llmSpawned))
            let preGateWaiter = Task { try await delayLLM.ensureStarted() }
            let now = CFAbsoluteTimeGetCurrent()
            let postGate = ColdLLMGate(pressAt: now, origin: .commandHotkey)
            postGate.markReleased(at: now + 0.2)
            let postGateWaiter = Task { try await delayLLM.ensureStarted(coldStartGate: postGate) }
            await waitUntil(message: "Both pre-gate and post-gate waiters joined") {
                await delayLLM.startWaiterCount >= 3
            }
            // Now let launch succeed so finishStart(.success(())) resumes both waiters into the hook!
            try Data("go".utf8).write(to: llmHealthGate)
            try await launcher.value
            await waitUntil(message: "Both joined waiters paused after successful launch") {
                enteredCount.withLock { $0 == 2 }
            }
            // Stop (and optionally replace) BEFORE waiters finish resuming validation
            await delayLLM.stop()
            var replacementPID: Int32 = 0
            if replaceBeforeResume {
                try await delayLLM.ensureStarted()
                replacementPID = await delayLLM.currentPIDs.child
                precondition(replacementPID > 0)
            }
            // Release paused waiters
            let toResume = releaseLock.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.released = true
                let w = s.waiters
                s.waiters.removeAll()
                return w
            }
            for cont in toResume { cont.resume() }
            var preCancelled = false
            var postCancelled = false
            do { try await preGateWaiter.value } catch is CancellationError { preCancelled = true }
            do { try await postGateWaiter.value } catch is CancellationError { postCancelled = true }
            precondition(preCancelled && postCancelled, "Delayed pre-gate and post-gate waiters must throw CancellationError after stop/replace (replace=\(replaceBeforeResume))")
            await delayLLM.debugSetOnWaiterResumed(nil)
            await delayLLM.stop()
            if replacementPID > 0 {
                expect(await waitUntilProcessDead(replacementPID))
            }
        }

        // 3f. NativeEngine.setLocalLLMModel patches config narrowly (preserves unknown keys) and stops running LLM
        clearScenarioEnv()
        let cfgURL = MurmConfig.configURL
        let initialJSON: [String: Any] = [
            "idle_policy_version": MurmConfig.currentIdlePolicyVersion,
            "default_mode": "raw",
            "custom_unknown_key": "keep-me",
        ]
        try JSONSerialization.data(withJSONObject: initialJSON, options: [.prettyPrinted, .sortedKeys]).write(to: cfgURL)
        let engine = NativeEngine(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1))
        try await engine.debugLLM.ensureStarted()
        expect(await engine.debugLLM.isRunning)
        await engine.setLocalLLMModel(repo: "local/other", file: fakeGGUF2.path)
        expect(!(await engine.debugLLM.isRunning), "Switching local model must stop running local LLM")
        let patched = try JSONSerialization.jsonObject(with: Data(contentsOf: cfgURL)) as! [String: Any]
        precondition(patched["llm_gguf_repo"] as? String == "local/other")
        precondition(patched["llm_gguf_file"] as? String == fakeGGUF2.path)
        precondition(patched["custom_unknown_key"] as? String == "keep-me")
        precondition(patched["default_mode"] as? String == "raw")
        // Corrupt config.json should not crash setLocalLLMModel
        try Data("{not json".utf8).write(to: cfgURL)
        await engine.setLocalLLMModel(repo: "local/third", file: fakeGGUF1.path)
        await engine.shutdown()
        print("Worker checks: 3/4 stop/start serialization and setLocalLLMModel verified")
    }

    // 4. Lease accounting (warmPrefix, double lease, dictation paths, cleanupLongSession)
    do {
        // 4a. warmPrefix in-flight guard blocks stopIfIdle
        clearScenarioEnv()
        let compGate = isolatedHome.appendingPathComponent("comp.gate")
        let compEntered = isolatedHome.appendingPathComponent("comp.entered")
        setenv("FAKE_LLM_COMPLETION_GATE", compGate.path, 1)
        setenv("FAKE_LLM_COMPLETION_ENTERED", compEntered.path, 1)
        let llm = NativeLLMService(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1), modelStore: HFModelStore())
        try await llm.ensureStarted()
        let warmTask = Task { await llm.warmPrefix(terms: ["Murm"]) }
        expect(await waitUntilFileExists(compEntered))
        expect(await llm.inFlightCount == 1, "warmPrefix must increment inFlightRequests")
        await llm.debugSetLastUsedAt(Date(timeIntervalSinceNow: -3600))
        await llm.stopIfIdle(olderThan: 1.0)
        expect(await llm.isRunning, "stopIfIdle must not unload during warmPrefix")
        try Data("go".utf8).write(to: compGate)
        await warmTask.value
        expect(await llm.inFlightCount == 0, "warmPrefix must decrement inFlightRequests")

        // 4b. Simultaneous double lease keeps worker protected after first release
        await llm.beginSession()
        await llm.beginSession()
        expect(await llm.activeSessionCount == 2)
        await llm.debugSetLastUsedAt(Date(timeIntervalSinceNow: -3600))
        await llm.endSession()
        expect(await llm.activeSessionCount == 1)
        await llm.stopIfIdle(olderThan: 1.0)
        expect(await llm.isRunning, "Remaining second lease must block stopIfIdle")
        await llm.endSession()
        expect(await llm.activeSessionCount == 0)
        await llm.debugSetLastUsedAt(Date(timeIntervalSinceNow: -3600))
        await llm.stopIfIdle(olderThan: 1.0)
        expect(!(await llm.isRunning), "Worker must unload once all leases end")

        // 4c. Dictation session LLM leases across Raw / Clean <1600B / Clean commit / Command->Raw / repeated cancel / factory cancel
        clearScenarioEnv()
        let dictCapture = isolatedHome.appendingPathComponent("dict_capture.jsonl")
        setenv("FAKE_LLM_CAPTURE_FILE", dictCapture.path, 1)
        let engine = NativeEngine(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1))
        _ = try await engine.debugASR.ensureStarted()
        try await engine.debugLLM.ensureStarted()

        // Raw: no LLM lease acquired
        do {
            let (s, c) = AsyncStream<Data>.makeStream()
            let sess = try await engine.startDictationSession(
                mode: "raw", style: "default", useClausePipeline: false, selectedText: "", context: "",
                pcmStream: s, onPreview: { _, _ in }
            )
            expect(await engine.debugLLM.activeSessionCount == 0)
            c.yield(Data(repeating: 1, count: 3200))
            c.finish()
            _ = try await sess.commit()
            expect(await engine.debugLLM.activeSessionCount == 0)
            expect(await engine.debugASR.activeSessionCount == 0)
        }

        // Clean <1600 bytes: lease held during session, released on early return
        do {
            let (s, c) = AsyncStream<Data>.makeStream()
            let sess = try await engine.startDictationSession(
                mode: "clean", style: "default", useClausePipeline: false, selectedText: "", context: "",
                pcmStream: s, onPreview: { _, _ in }
            )
            expect(await engine.debugLLM.activeSessionCount == 1)
            c.yield(Data(repeating: 1, count: 800))
            c.finish()
            let res = try await sess.commit()
            precondition(res.historyID == 0)
            expect(await engine.debugLLM.activeSessionCount == 0)
            expect(await engine.debugASR.activeSessionCount == 0)
        }

        // Clean normal commit (warm LLM still leased during session!)
        do {
            let (s, c) = AsyncStream<Data>.makeStream()
            let sess = try await engine.startDictationSession(
                mode: "clean", style: "default", useClausePipeline: false, selectedText: "", context: "",
                pcmStream: s, onPreview: { _, _ in }
            )
            expect(await engine.debugLLM.activeSessionCount == 1)
            c.yield(Data(repeating: 2, count: 3200))
            c.finish()
            let res = try await sess.commit()
            precondition(!res.cleanText.isEmpty)
            expect(await engine.debugLLM.activeSessionCount == 0)
            expect(await engine.debugASR.activeSessionCount == 0)
        }

        // Command -> Raw fallback: lease acquired for command, released on fallback
        do {
            let countBefore = readJSONLines(from: dictCapture).count
            let (s, c) = AsyncStream<Data>.makeStream()
            let sess = try await engine.startDictationSession(
                mode: "command", style: "default", useClausePipeline: false, selectedText: "", context: "",
                pcmStream: s, onPreview: { _, _ in }, fallbackMode: "raw"
            )
            expect(await engine.debugLLM.activeSessionCount == 1)
            c.yield(Data(repeating: 3, count: 3200))
            c.finish()
            _ = try await sess.commit()
            expect(await engine.debugLLM.activeSessionCount == 0)
            expect(await engine.debugASR.activeSessionCount == 0)
            precondition(readJSONLines(from: dictCapture).count == countBefore, "Command->Raw fallback must not call LLM")
        }

        // Repeated cancel(): idempotent lease release
        do {
            let (s, c) = AsyncStream<Data>.makeStream()
            let sess = try await engine.startDictationSession(
                mode: "clean", style: "default", useClausePipeline: false, selectedText: "", context: "",
                pcmStream: s, onPreview: { _, _ in }
            )
            expect(await engine.debugLLM.activeSessionCount == 1)
            c.finish()
            await sess.cancel()
            await sess.cancel()
            expect(await engine.debugLLM.activeSessionCount == 0)
            expect(await engine.debugASR.activeSessionCount == 0)
        }

        // Dictation commit() failure releases both ASR and LLM leases
        await engine.debugLLM.stop()
        clearScenarioEnv()
        setenv("FAKE_LLM_FAIL_ON_CALL", "1", 1)
        do {
            try await engine.debugLLM.ensureStarted()
            let (s, c) = AsyncStream<Data>.makeStream()
            let sess = try await engine.startDictationSession(
                mode: "clean", style: "default", useClausePipeline: false, selectedText: "", context: "",
                pcmStream: s, onPreview: { _, _ in }
            )
            expect(await engine.debugASR.activeSessionCount == 1)
            expect(await engine.debugLLM.activeSessionCount == 1)
            c.yield(Data(repeating: 4, count: 3200))
            c.finish()
            var commitFailed = false
            do { _ = try await sess.commit() } catch { commitFailed = true }
            precondition(commitFailed, "Dictation commit must throw on LLM HTTP 500")
            expect(await engine.debugASR.activeSessionCount == 0, "ASR lease must release on commit failure")
            expect(await engine.debugLLM.activeSessionCount == 0, "LLM lease must release on commit failure")
        }

        await engine.shutdown()

        // Factory cancellation while ASR startup is blocked -> 0 leaked leases, spawned ASR dead
        clearScenarioEnv()
        let fGate = isolatedHome.appendingPathComponent("factory_asr.gate")
        let fSpawned = isolatedHome.appendingPathComponent("factory_asr.spawned")
        let fLog = isolatedHome.appendingPathComponent("factory_asr.pids")
        setenv("FAKE_ASR_READY_GATE", fGate.path, 1)
        setenv("FAKE_ASR_SPAWNED_MARKER", fSpawned.path, 1)
        setenv("FAKE_ASR_PID_LOG", fLog.path, 1)
        let cancelEngine = NativeEngine(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1))
        let (fs, fc) = AsyncStream<Data>.makeStream()
        let factoryTask = Task {
            try await cancelEngine.startDictationSession(
                mode: "clean", style: "default", useClausePipeline: false, selectedText: "", context: "",
                pcmStream: fs, onPreview: { _, _ in }
            )
        }
        expect(await waitUntilFileExists(fSpawned))
        factoryTask.cancel()
        fc.finish()
        var factoryCancelled = false
        do { _ = try await factoryTask.value } catch is CancellationError { factoryCancelled = true }
        precondition(factoryCancelled)
        expect(await cancelEngine.debugASR.activeSessionCount == 0)
        expect(await cancelEngine.debugLLM.activeSessionCount == 0)
        await cancelEngine.shutdown()
        for pid in readRecordedPIDs(from: fLog) {
            expect(await waitUntilProcessDead(pid))
        }

        // 4d. cleanupLongSession multi-chunk lease: startup failure, mid-chunk error, mid-chunk hold/cancel, success
        clearScenarioEnv()
        let longEngine = NativeEngine(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1))
        let longID = "2026-12-27_00-00-00_lease"
        let (_, lAudioURL, lMDURL) = try longEngine.store.prepareLongSessionDirectory(sessionID: longID)
        try Data().write(to: lAudioURL)
        let segText1 = String(repeating: "第一段长文本测试内容。", count: 35)
        let segText2 = String(repeating: "第二段长文本测试内容。", count: 35)
        let longRec = LongRecordingRecord(
            id: longID, title: "Lease Test", createdAt: 1_798_000_000, updatedAt: 1_798_000_000,
            durationS: 60, status: "completed", audioPath: lAudioURL.path, markdownPath: lMDURL.path,
            segments: [
                TranscriptSegment(id: 0, startS: 0, endS: 30, text: segText1),
                TranscriptSegment(id: 1, startS: 30, endS: 60, text: segText2),
            ],
            rawText: "\(segText1)\n\(segText2)", cleanText: nil, asrModel: "fake-asr", llmModel: nil
        )
        expect(await longEngine.store.upsertLongSessionAsync(longRec))

        // Startup failure (fake binary exits immediately before /health)
        let failingLLMScript = isolatedHome.appendingPathComponent("failing_llm.sh")
        try writeExecutableScript("#!/bin/sh\nexit 1\n", to: failingLLMScript)
        setenv("MURM_LLAMA_BINARY", failingLLMScript.path, 1)
        let failStartEngine = NativeEngine(config: makeIsolatedConfig(asrModelDir: fakeASRModelDir, ggufFile: fakeGGUF1))
        var startupFailed = false
        do { _ = try await failStartEngine.cleanupLongSession(id: longID) } catch { startupFailed = true }
        precondition(startupFailed)
        expect(await failStartEngine.debugLLM.activeSessionCount == 0)
        await failStartEngine.shutdown()
        setenv("MURM_LLAMA_BINARY", fakeLLMScript.path, 1)

        // Mid-chunk failure (call 1 = warmPrefix, call 2 = chunk 1 ok, call 3 = chunk 2 HTTP 500)
        clearScenarioEnv()
        let midCounter = isolatedHome.appendingPathComponent("mid_fail_counter.txt")
        setenv("FAKE_LLM_FAIL_ON_CALL", "3", 1)
        setenv("FAKE_LLM_CALL_COUNTER", midCounter.path, 1)
        var midFailed = false
        do { _ = try await longEngine.cleanupLongSession(id: longID) } catch { midFailed = true }
        precondition(midFailed)
        precondition((try? String(contentsOf: midCounter, encoding: .utf8)) == "3", "Expected chunk 2 failure on call 3")
        expect(await longEngine.debugLLM.activeSessionCount == 0)
        await longEngine.debugLLM.stop()

        // Mid-chunk hold & cancel (pre-start LLM without warmTerms so gate pauses chunk 1 itself; stopIfIdle must stay blocked)
        clearScenarioEnv()
        let lGate = isolatedHome.appendingPathComponent("long_comp.gate")
        let lEntered = isolatedHome.appendingPathComponent("long_comp.entered")
        setenv("FAKE_LLM_COMPLETION_GATE", lGate.path, 1)
        setenv("FAKE_LLM_COMPLETION_ENTERED", lEntered.path, 1)
        try await longEngine.debugLLM.ensureStarted()
        let longCancelTask = Task { try await longEngine.cleanupLongSession(id: longID) }
        expect(await waitUntilFileExists(lEntered))
        expect(await longEngine.debugLLM.activeSessionCount == 1)
        await longEngine.debugLLM.debugSetLastUsedAt(Date(timeIntervalSinceNow: -3600))
        await longEngine.debugLLM.stopIfIdle(olderThan: 1.0)
        expect(await longEngine.debugLLM.isRunning, "cleanupLongSession lease must block stopIfIdle")
        longCancelTask.cancel()
        try Data("go".utf8).write(to: lGate)
        var longCancelled = false
        do { _ = try await longCancelTask.value } catch { longCancelled = true }
        precondition(longCancelled)
        expect(await longEngine.debugLLM.activeSessionCount == 0)
        await longEngine.debugLLM.stop()

        // Between-chunks hold with inFlightCount == 0: lease alone must block stopIfIdle
        clearScenarioEnv()
        let betweenEntered = DispatchSemaphore(value: 0)
        let betweenGate = DispatchSemaphore(value: 0)
        let betweenTask = Task {
            try await longEngine.cleanupLongSession(id: longID) { msg in
                if msg.contains("Cleaning 2 /") {
                    betweenEntered.signal()
                    _ = betweenGate.wait(timeout: .now() + 5.0)
                }
            }
        }
        precondition(betweenEntered.wait(timeout: .now() + 10.0) == .success, "cleanupLongSession must reach chunk 2 progress")
        expect(await longEngine.debugLLM.inFlightCount == 0, "inFlightCount must be 0 between chunks")
        expect(await longEngine.debugLLM.activeSessionCount == 1, "activeSessionCount must stay 1 between chunks")
        await longEngine.debugLLM.debugSetLastUsedAt(Date(timeIntervalSinceNow: -3600))
        await longEngine.debugLLM.stopIfIdle(olderThan: 1.0)
        expect(await longEngine.debugLLM.isRunning, "cleanupLongSession lease must block stopIfIdle between chunks when inFlightCount == 0")
        betweenGate.signal()
        let betweenRes = try await betweenTask.value
        precondition(betweenRes.cleanText != nil && !(betweenRes.cleanText?.isEmpty ?? true))
        expect(await longEngine.debugLLM.activeSessionCount == 0)

        // Store persistence failure during cleanupLongSession releases lease
        let delBeforeSaveID = "2026-12-27_00-00-01_storefail"
        let (_, sfAudioURL, sfMDURL) = try longEngine.store.prepareLongSessionDirectory(sessionID: delBeforeSaveID)
        try Data().write(to: sfAudioURL)
        let sfRec = LongRecordingRecord(
            id: delBeforeSaveID, title: "Store Fail", createdAt: 1_798_000_010, updatedAt: 1_798_000_010,
            durationS: 60, status: "completed", audioPath: sfAudioURL.path, markdownPath: sfMDURL.path,
            segments: [
                TranscriptSegment(id: 0, startS: 0, endS: 30, text: segText1),
                TranscriptSegment(id: 1, startS: 30, endS: 60, text: segText2),
            ],
            rawText: "\(segText1)\n\(segText2)", cleanText: nil, asrModel: "fake-asr", llmModel: nil
        )
        expect(await longEngine.store.upsertLongSessionAsync(sfRec))
        let sfEntered = DispatchSemaphore(value: 0)
        let sfGate = DispatchSemaphore(value: 0)
        let sfTask = Task {
            try await longEngine.cleanupLongSession(id: delBeforeSaveID) { msg in
                if msg.contains("Cleaning 2 /") {
                    sfEntered.signal()
                    _ = sfGate.wait(timeout: .now() + 5.0)
                }
            }
        }
        precondition(sfEntered.wait(timeout: .now() + 10.0) == .success, "Store-fail cleanupLongSession must reach chunk 2")
        expect(await longEngine.store.deleteLongSessionAsync(id: delBeforeSaveID))
        sfGate.signal()
        var storeFailed = false
        do { _ = try await sfTask.value } catch { storeFailed = true }
        precondition(storeFailed, "cleanupLongSession must throw when store update fails")
        expect(await longEngine.debugLLM.activeSessionCount == 0, "LLM lease must release on store failure")

        // Success across multiple chunks
        clearScenarioEnv()
        let cleaned = try await longEngine.cleanupLongSession(id: longID)
        precondition(cleaned.cleanText != nil && !(cleaned.cleanText?.isEmpty ?? true))
        expect(await longEngine.debugLLM.activeSessionCount == 0)
        await longEngine.shutdown()
        print("Worker checks: 4/4 leases verified")
    }
}
#endif
