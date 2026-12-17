import Darwin
import Foundation

struct DictationResult: Sendable {
    let historyID: Int
    let rawText: String
    let cleanText: String
    let durationS: Double
    let releaseE2EMS: Double
}

enum RuntimeStatusSource: Sendable {
    case asr
    case llm
}

/// Self-contained in-process native runtime orchestrator.
/// Manages `qwen3_asr_server` (Stage-1 MLX C++), `llama-server` / remote OpenAI API (Stage-2),
/// native SQLite persistence (`~/.murm/murm.db`), and idle auto-unload.
final class NativeEngine: @unchecked Sendable {
    private let config: MurmConfig
    let store: MurmStore
    private let modelStore: HFModelStore
    private let asr: NativeASRSupervisor
    private let llm: NativeLLMService
    private let startedAt = Date()

    private var watchdogTask: Task<Void, Never>?

    init(config: MurmConfig = MurmConfig.load()) {
        self.config = config
        self.store = MurmStore(config: config)
        self.modelStore = HFModelStore()
        self.asr = NativeASRSupervisor(config: config, modelStore: modelStore)
        self.llm = NativeLLMService(config: config, modelStore: modelStore)
        startIdleWatchdog()
    }

    deinit {
        watchdogTask?.cancel()
    }

    var initialConfig: MurmConfig { config }

    func setLocalLLMModel(repo: String, file: String) async {
        var updated = MurmConfig.load()
        updated.llmGGUFRepo = repo
        updated.llmGGUFFile = file
        updated.save()
        await llm.updateLocalModel(repo: repo, file: file)
    }

    // MARK: - Status & Telemetry

    func status() async -> DaemonStatusResponse {
        let appPID = getpid()
        let appMem = ProcessMemory.measure(pid: appPID)
        let asrSt = await asr.status()
        let llmSt = await llm.status()
        let counts = await store.countsAsync()

        let totalFP = (appMem.footprint_mb ?? 0)
            + (asrSt.memory.footprint_mb ?? 0)
            + (llmSt.memory.footprint_mb ?? 0)

        return DaemonStatusResponse(
            daemon: DaemonInfo(
                pid: Int(appPID),
                uptime_s: ((Date().timeIntervalSince(startedAt)) * 10).rounded() / 10,
                socket: "native-in-process",
                http_url: nil,
                memory: appMem
            ),
            asr: asrSt,
            llm: llmSt,
            combined_footprint_mb: (totalFP * 10).rounded() / 10,
            dictionary_terms: counts.terms,
            snippets_count: counts.snippets
        )
    }

    func warmup(
        asr warmASR: Bool = true,
        llm warmLLM: Bool = false,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws {
        if warmASR {
            _ = try await asr.ensureStarted(onStatus: onStatus)
        }
        if warmLLM {
            let terms = Prompts.formatGlossaryEntries(await store.listTermsAsync())
            try await llm.ensureStarted(warmTerms: terms, onStatus: onStatus)
        }
    }

    func unload(target: String = "llm") async {
        if target == "llm" || target == "all" {
            await llm.stop()
        }
        if target == "asr" || target == "all" {
            await asr.stop()
        }
    }

    func shutdown() async {
        watchdogTask?.cancel()
        watchdogTask = nil
        await llm.stop()
        await asr.stop()
    }

    /// Best-effort synchronous SIGTERM for `applicationWillTerminate` so no orphan C++ servers remain.
    /// Reads live PIDs updated immediately after `proc.run()` inside each supervisor.
    func shutdownSync() {
        llm.terminateSync()
        asr.terminateSync()
        store.flushRecordings()
    }

    // MARK: - Idle Watchdog

    private func startIdleWatchdog() {
        watchdogTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let self else { return }

                // Atomic idle check + stop inside each actor prevents TOCTOU races with active sessions.
                await self.llm.stopIfIdle(olderThan: self.config.llmIdleUnloadS)
                await self.asr.stopIfIdle(olderThan: self.config.asrIdleUnloadS)
            }
        }
    }

    // MARK: - Store CRUD (Async Native SQLite — Never Blocks @MainActor)

    func recentHistoryAsync(limit: Int = 8) async -> [HistoryItem] {
        await store.recentHistoryAsync(limit: limit)
    }

    func listDictionaryAsync() async -> [DictionaryEntry] {
        await store.listTermsAsync()
    }

    func addDictionaryTerms(_ terms: [String], note: String = "") async -> [DictionaryEntry] {
        let storeRef = store
        let updated = await Task.detached(priority: .userInitiated) {
            for t in terms {
                storeRef.addTerm(t, note: note)
            }
            return storeRef.listTerms()
        }.value
        schedulePrefixRewarm(entries: updated)
        return updated
    }

    func removeDictionaryTerm(_ term: String) async -> [DictionaryEntry] {
        let storeRef = store
        let (removed, updated) = await Task.detached(priority: .userInitiated) {
            let didRemove = storeRef.removeTerm(term)
            return (didRemove, storeRef.listTerms())
        }.value
        if removed {
            schedulePrefixRewarm(entries: updated)
        }
        return updated
    }

    func listSnippetsAsync() async -> [SnippetEntry] {
        await store.listSnippetsAsync()
    }

    func addSnippet(trigger: String, expansion: String) async -> [SnippetEntry] {
        let storeRef = store
        return await Task.detached(priority: .userInitiated) {
            storeRef.addSnippet(trigger: trigger, expansion: expansion)
            return storeRef.listSnippets()
        }.value
    }

    func removeSnippet(trigger: String) async -> [SnippetEntry] {
        let storeRef = store
        return await Task.detached(priority: .userInitiated) {
            _ = storeRef.removeSnippet(trigger: trigger)
            return storeRef.listSnippets()
        }.value
    }

    private func schedulePrefixRewarm(entries: [DictionaryEntry]) {
        let terms = Prompts.formatGlossaryEntries(entries)
        Task.detached(priority: .utility) { [weak self] in
            guard let self, await self.llm.isRunning else { return }
            await self.llm.warmPrefix(terms: terms)
        }
    }

    // MARK: - Dictation Session Factory

    func startDictationSession(
        mode: String,
        style: String,
        useClausePipeline: Bool,
        selectedText: String,
        context: String,
        pcmStream: AsyncStream<Data>,
        onPreview: @escaping @Sendable (_ text: String, _ pipelinedClauses: Int) -> Void,
        onStatus: (@Sendable (RuntimeStatusSource, String) -> Void)? = nil
    ) async throws -> NativeDictationSession {
        try Task.checkCancellation()

        let dictRows = await store.listTermsAsync()
        let asrTerms = dictRows.map(\.term)
        let llmTerms = Prompts.formatGlossaryEntries(dictRows)
        let hotwordPrompt = Prompts.buildASRHotwordPrompt(
            terms: asrTerms,
            modelRepo: config.asrModelRepo
        )
        let normStyle = Prompts.normalizeStyle(style)

        // Pre-warm Stage-2 LLM in parallel during speech if Clean or Command mode.
        // Scoped under `.llm` so ASR completion never wipes an active LLM download message.
        if mode != "raw", !(await llm.isRunning) {
            let llmService = llm
            let warmTerms = llmTerms
            Task.detached(priority: .userInitiated) {
                try? await llmService.ensureStarted(
                    warmTerms: warmTerms,
                    onStatus: { msg in onStatus?(.llm, msg) }
                )
                onStatus?(.llm, "")
            }
        }

        // Hold an active ASR session count across handshake + recording + commit so the
        // idle watchdog can never unload `qwen3_asr_server` mid-dictation.
        await asr.beginSession()
        var ws: URLSessionWebSocketTask?
        var sessionID = ""
        do {
            (ws, sessionID) = try await asr.openRealtime(
                finalPrompt: hotwordPrompt,
                language: nil,
                onStatus: { msg in onStatus?(.asr, msg) }
            )
            onStatus?(.asr, "")
        } catch {
            onStatus?(.asr, "")
            if Task.isCancelled || error is CancellationError {
                await asr.endSession()
                throw CancellationError()
            }
            // Keep draining the mic even when the preview server fails. On release,
            // try a full decode and preserve the WAV if that also fails.
            onStatus?(.asr, "Preview unavailable · will transcribe on release")
        }

        if Task.isCancelled {
            ws?.cancel(with: .normalClosure, reason: nil)
            await asr.endSession()
            throw CancellationError()
        }

        let pipeline: ClausePipeline?
        if mode == "clean" && useClausePipeline {
            let llmService = llm
            let termsCopy = llmTerms
            let styleCopy = normStyle
            let ctxCopy = context
            pipeline = ClausePipeline(
                cleanupFn: { clause in
                    try await llmService.cleanup(
                        rawText: clause,
                        terms: termsCopy,
                        style: styleCopy,
                        context: ctxCopy
                    )
                }
            )
        } else {
            pipeline = nil
        }

        let session = NativeDictationSession(
            config: config,
            store: store,
            asr: asr,
            llm: llm,
            ws: ws,
            asrSessionID: sessionID,
            mode: mode,
            style: normStyle,
            selectedText: selectedText,
            context: context,
            hotwordPrompt: hotwordPrompt,
            llmTerms: llmTerms,
            pipeline: pipeline,
            onPreview: onPreview
        )
        await session.start(pcmStream: pcmStream)
        return session
    }

    // MARK: - Long Recording Sessions & Post-Processing

    func startLongRecordingSession(
        pcmStream: AsyncStream<Data>,
        silenceAutoStopSeconds: Double = 0,
        onUpdate: @escaping @Sendable (LongRecordingUpdate) -> Void,
        onStatus: (@Sendable (RuntimeStatusSource, String) -> Void)? = nil,
        onSilenceAutoStop: (@Sendable () -> Void)? = nil
    ) async throws -> LongRecordingSession {
        try Task.checkCancellation()

        let now = Date()
        let idFormatter = DateFormatter()
        idFormatter.locale = Locale(identifier: "en_US_POSIX")
        idFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let suffix = String(UUID().uuidString.prefix(4)).lowercased()
        let sessionID = "\(idFormatter.string(from: now))_\(suffix)"

        let titleFormatter = DateFormatter()
        titleFormatter.dateFormat = "MMM d, HH:mm"
        let defaultTitle = "Session · \(titleFormatter.string(from: now))"

        let (_, audioURL, markdownURL) = try store.prepareLongSessionDirectory(sessionID: sessionID)
        let wavWriter = try StreamingWAVWriter(
            url: audioURL,
            sampleRate: config.sampleRate,
            channels: config.channels
        )

        let record = LongRecordingRecord(
            id: sessionID,
            title: defaultTitle,
            createdAt: now.timeIntervalSince1970,
            updatedAt: now.timeIntervalSince1970,
            durationS: 0,
            status: "recording",
            audioPath: audioURL.path,
            markdownPath: markdownURL.path,
            segments: [],
            rawText: "",
            cleanText: nil,
            summaryText: nil,
            asrModel: config.asrModelRepo,
            llmModel: nil
        )

        await asr.beginSession()
        var ws: URLSessionWebSocketTask?
        do {
            let (socket, _) = try await asr.openRealtime(
                finalPrompt: "",
                language: nil,
                onStatus: { msg in onStatus?(.asr, msg) }
            )
            onStatus?(.asr, "")
            ws = socket
        } catch {
            onStatus?(.asr, "")
            if Task.isCancelled || error is CancellationError {
                wavWriter.close()
                await asr.endSession()
                throw CancellationError()
            }
            // Keep recording audio to disk even if ASR cold-start/connect fails; session will auto-reconnect.
            onStatus?(.asr, "ASR unavailable · recording audio to disk")
        }

        if Task.isCancelled {
            ws?.cancel(with: .normalClosure, reason: nil)
            wavWriter.close()
            await asr.endSession()
            throw CancellationError()
        }

        let session = LongRecordingSession(
            config: config,
            store: store,
            asr: asr,
            record: record,
            wavWriter: wavWriter,
            ws: ws,
            silenceAutoStopSeconds: silenceAutoStopSeconds,
            onUpdate: onUpdate,
            onStatus: onStatus,
            onSilenceAutoStop: onSilenceAutoStop
        )
        await session.start(pcmStream: pcmStream)
        return session
    }

    func listLongSessionsAsync(limit: Int = 100) async -> [LongRecordingRecord] {
        await store.listLongSessionsAsync(limit: limit)
    }

    func renameLongSessionAsync(id: String, title: String) async -> LongRecordingRecord? {
        await store.renameLongSessionAsync(id: id, title: title)
    }

    func deleteLongSessionAsync(id: String) async -> Bool {
        await store.deleteLongSessionAsync(id: id)
    }

    func combineLongSessionsAsync(
        ids: [String],
        title: String? = nil,
        deleteOriginals: Bool = false
    ) async throws -> LongRecordingRecord {
        try await LongSessionCombiner.combine(
            store: store,
            ids: ids,
            title: title,
            deleteOriginals: deleteOriginals
        )
    }

    func cleanupLongSession(
        id: String,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> LongRecordingRecord {
        guard let record = store.getLongSession(id: id) else {
            throw NSError(
                domain: "MurmLongSession",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Session not found."]
            )
        }
        let chunks = Prompts.chunkLongText(
            segments: record.segments,
            rawText: record.rawText,
            maxChars: 550
        )
        guard !chunks.isEmpty else {
            throw NSError(
                domain: "MurmLongSession",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "No transcript text to clean."]
            )
        }

        let dictRows = await store.listTermsAsync()
        let llmTerms = Prompts.formatGlossaryEntries(dictRows)
        let snippets = await store.listSnippetsAsync()

        try await llm.ensureStarted(warmTerms: llmTerms) { msg in
            if !msg.isEmpty { onProgress?(msg) }
        }

        var cleanedParts: [String] = []
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            onProgress?("Cleaning \(index + 1) / \(chunks.count)…")
            let res = try await llm.cleanup(
                rawText: chunk,
                terms: llmTerms,
                style: "default",
                context: "",
                maxTokens: 1024
            )
            let part = Prompts.applySnippets(res.cleanText, snippets: snippets)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty {
                cleanedParts.append(part)
            }
        }

        let finalClean = cleanedParts.joined(separator: "\n\n")
        let modelLabel = await llm.displayModelName
        guard let updated = await store.updateLongSessionPostProcessAsync(
            id: id,
            cleanText: finalClean,
            llmModel: modelLabel
        ) else {
            throw NSError(
                domain: "MurmLongSession",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Failed to save cleaned transcript."]
            )
        }
        return updated
    }

    func summarizeLongSession(
        id: String,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> LongRecordingRecord {
        guard let record = store.getLongSession(id: id) else {
            throw NSError(
                domain: "MurmLongSession",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Session not found."]
            )
        }

        let sourceText: String
        let sourceSegments: [TranscriptSegment]
        if let clean = record.cleanText?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty {
            sourceText = clean
            sourceSegments = []
        } else {
            sourceText = record.rawText
            sourceSegments = record.segments
        }

        let chunks = Prompts.chunkLongText(
            segments: sourceSegments,
            rawText: sourceText,
            maxChars: 1800
        )
        guard !chunks.isEmpty else {
            throw NSError(
                domain: "MurmLongSession",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "No transcript text to summarize."]
            )
        }

        let dictRows = await store.listTermsAsync()
        let llmTerms = Prompts.formatGlossaryEntries(dictRows)

        try await llm.ensureStarted(warmTerms: llmTerms) { msg in
            if !msg.isEmpty { onProgress?(msg) }
        }

        let summaryText: String
        if chunks.count == 1 {
            try Task.checkCancellation()
            onProgress?("Summarizing…")
            let res = try await llm.summarizeLongTranscript(
                transcript: chunks[0],
                terms: llmTerms,
                maxTokens: 1024
            )
            summaryText = res.cleanText
        } else {
            var partials: [String] = []
            for (index, chunk) in chunks.enumerated() {
                try Task.checkCancellation()
                onProgress?("Summarizing part \(index + 1) / \(chunks.count)…")
                let res = try await llm.summarizeLongTranscript(
                    transcript: chunk,
                    terms: llmTerms,
                    maxTokens: 768
                )
                let trimmed = res.cleanText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    partials.append(trimmed)
                }
            }
            try Task.checkCancellation()
            onProgress?("Combining summary…")
            let combined = try await llm.reduceLongSummaries(
                chunkSummaries: partials,
                terms: llmTerms,
                maxTokens: 1024
            )
            summaryText = combined.cleanText
        }

        let modelLabel = await llm.displayModelName
        guard let updated = await store.updateLongSessionPostProcessAsync(
            id: id,
            summaryText: summaryText,
            llmModel: modelLabel
        ) else {
            throw NSError(
                domain: "MurmLongSession",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Failed to save summary."]
            )
        }
        return updated
    }
}

// MARK: - Active Dictation Session

actor NativeDictationSession {
    private let config: MurmConfig
    private let store: MurmStore
    private let asr: NativeASRSupervisor
    private let llm: NativeLLMService
    private let ws: URLSessionWebSocketTask?
    private let asrSessionID: String

    private let mode: String
    private let style: String
    private let selectedText: String
    private let context: String
    private let hotwordPrompt: String
    private let llmTerms: [String]
    private let pipeline: ClausePipeline?
    private let onPreview: @Sendable (_ text: String, _ pipelinedClauses: Int) -> Void

    private var pcmBuffer = Data()
    private var wsSkipped = false
    private var isCommitting = false
    private var isClosed = false
    private var sessionEnded = false
    private var latestSegments: [Int: String] = [:]
    private var relayTask: Task<Void, Never>?
    private var pcmPumpTask: Task<Void, Never>?

    init(
        config: MurmConfig,
        store: MurmStore,
        asr: NativeASRSupervisor,
        llm: NativeLLMService,
        ws: URLSessionWebSocketTask?,
        asrSessionID: String,
        mode: String,
        style: String,
        selectedText: String,
        context: String,
        hotwordPrompt: String,
        llmTerms: [String],
        pipeline: ClausePipeline?,
        onPreview: @escaping @Sendable (_ text: String, _ pipelinedClauses: Int) -> Void
    ) {
        self.config = config
        self.store = store
        self.asr = asr
        self.llm = llm
        self.ws = ws
        self.wsSkipped = ws == nil
        self.asrSessionID = asrSessionID
        self.mode = mode
        self.style = style
        self.selectedText = selectedText
        self.context = context
        self.hotwordPrompt = hotwordPrompt
        self.llmTerms = llmTerms
        self.pipeline = pipeline
        self.onPreview = onPreview
    }

    /// Starts the realtime preview receiver and a single-consumer FIFO PCM pump so chunks
    /// can never be reordered by Swift actor reentrancy.
    func start(pcmStream: AsyncStream<Data>) {
        relayTask = Task { [weak self, ws] in
            guard let wsTask = ws else { return }
            while !Task.isCancelled {
                do {
                    let msg = try await wsTask.receive()
                    guard case .string(let txt) = msg,
                          let data = txt.data(using: .utf8),
                          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          let mtype = obj["type"] as? String
                    else { continue }

                    if mtype == "transcription.segment" {
                        let segID = (obj["segment_id"] as? Int) ?? 0
                        let isFinal = (obj["is_final"] as? Bool) ?? false
                        let text = (obj["text"] as? String) ?? ""
                        await self?.handlePreviewSegment(segID: segID, text: text, isFinal: isFinal)
                    } else if mtype == "transcription.completed" {
                        break
                    }
                } catch {
                    break
                }
            }
        }

        pcmPumpTask = Task { [weak self] in
            for await chunk in pcmStream {
                guard let self else { break }
                await self.consumePCMChunk(chunk)
            }
        }
    }

    private func consumePCMChunk(_ chunk: Data) async {
        guard !isClosed, !chunk.isEmpty else { return }
        pcmBuffer.append(chunk)
        await asr.touchActivity()

        // If the user has already released the hotkey (commit started) or the preview WS failed,
        // skip realtime preview WS sends and rely on the complete WAV transcription in `commit()`.
        guard let ws, !isCommitting, !wsSkipped else {
            wsSkipped = true
            return
        }
        do {
            try await NativeASRSupervisor.sendPCM16Chunk(ws: ws, pcmBytes: chunk)
        } catch {
            wsSkipped = true
        }
    }

    private func handlePreviewSegment(segID: Int, text: String, isFinal: Bool) async {
        guard !isClosed, !isCommitting else { return }
        latestSegments[segID] = text
        let fullPreview = latestSegments.keys.sorted()
            .compactMap { latestSegments[$0] }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var locked = 0
        if let pipeline, !fullPreview.isEmpty {
            _ = await pipeline.onPreview(fullPreview, segmentIsFinal: isFinal)
            locked = await pipeline.lockedCount
        }
        onPreview(fullPreview, locked)
    }

    private func endASRSessionOnce() async {
        guard !sessionEnded else { return }
        sessionEnded = true
        await asr.endSession()
    }

    /// Drains the finished `pcmStream`, transcribes the complete WAV audio, runs Stage-2 cleanup,
    /// and unconditionally tears down WebSocket, pipeline, and ASR active-session tracking on exit.
    func commit() async throws -> DictationResult {
        isCommitting = true

        // Drain all remaining buffered PCM chunks (including trailing tail) in exact FIFO order.
        let pump = pcmPumpTask
        pcmPumpTask = nil
        await pump?.value

        isClosed = true
        relayTask?.cancel()
        relayTask = nil

        let tRelease = CFAbsoluteTimeGetCurrent()
        let bytesPerSec = Double(max(1, config.sampleRate * config.channels * 2))
        let durationS = ((Double(pcmBuffer.count) / bytesPerSec) * 100).rounded() / 100

        var wsClosed = false
        var pipelineCleanedUp = false

        if pcmBuffer.count < 1600 {
            await pipeline?.cancel()
            pipelineCleanedUp = true
            ws?.cancel(with: .normalClosure, reason: nil)
            wsClosed = true
            await endASRSessionOnce()
            return DictationResult(historyID: 0, rawText: "", cleanText: "", durationS: durationS, releaseE2EMS: 0)
        }
        let shortFullDecode = wsSkipped
            || (config.asrShortUtteranceFullDecodeS > 0 && durationS <= config.asrShortUtteranceFullDecodeS)
        let wavBytes = NativeASRSupervisor.pcm16ToWAV(
            pcmBuffer,
            sampleRate: config.sampleRate,
            channels: config.channels
        )
        var rawText = ""
        var stage = "asr"
        var timings: [String: Any] = ["asr_full_decode": shortFullDecode]
        let llmModelLabel: String? = (mode == "raw") ? nil : await llm.displayModelName
        func persist(_ cleanText: String, preSnippetText: String?, failureStage: String? = nil) -> Int {
            let modeLabel = (mode == "clean" && style != "default") ? "\(mode):\(style)" : mode
            return store.recordHistory(
                source: mode == "command" ? "stream:cmd" : "stream",
                mode: modeLabel,
                durationS: durationS,
                rawText: rawText,
                cleanText: cleanText,
                timings: timings,
                asrModel: config.asrModelRepo,
                llmModel: llmModelLabel,
                context: context,
                style: style,
                dictionary: llmTerms,
                wav: wavBytes,
                preSnippetText: preSnippetText, failureStage: failureStage
            )
        }

        do {
            try Task.checkCancellation()
            CrashDiagnostics.breadcrumb("sess.commit.asr")
            let (transcript, asrReleaseMS) = try await asr.transcribeWAV(
                wavBytes: wavBytes,
                prompt: hotwordPrompt,
                language: nil,
                realtimeSession: shortFullDecode ? nil : asrSessionID,
                guessAutoLanguage: true
            )
            rawText = transcript
            timings["asr_release_ms"] = asrReleaseMS
            stage = "llm"
            ws?.cancel(with: .normalClosure, reason: nil)
            wsClosed = true
            try Task.checkCancellation()

            var preSnippetText = ""
            var llmInfo: [String: Any] = [
                "llm_ms": 0.0,
                "llm_ttft_ms": 0.0,
                "prefix_cache_hit": false,
            ]
            let snippets = await store.listSnippetsAsync()
            CrashDiagnostics.breadcrumb("sess.commit.llm:\(mode)")

            if Prompts.isNoiseOrHotwordEcho(rawText) {
                await pipeline?.cancel()
                pipelineCleanedUp = true
            } else if mode == "raw" {
                await pipeline?.cancel()
                pipelineCleanedUp = true
                preSnippetText = Prompts.deterministicCleanup(rawText)
            } else if mode == "command" {
                await pipeline?.cancel()
                pipelineCleanedUp = true
                let res = try await llm.commandRewrite(
                    selectedText: selectedText,
                    instruction: rawText,
                    terms: llmTerms
                )
                preSnippetText = res.cleanText
                llmInfo = [
                    "llm_ms": res.totalMS,
                    "llm_ttft_ms": res.ttftMS,
                    "llm_tps": res.tps,
                    "cached_prefix_tokens": res.cachedPrefixTokens,
                    "prefix_cache_hit": res.prefixCacheHit,
                ]
            } else if let pipeline {
                let (cleaned, pInfo) = try await pipeline.finalize(rawText)
                pipelineCleanedUp = true
                preSnippetText = cleaned
                llmInfo = pInfo
            } else {
                let res = try await llm.cleanup(
                    rawText: rawText,
                    terms: llmTerms,
                    style: style,
                    context: context
                )
                preSnippetText = res.cleanText
                llmInfo = [
                    "llm_ms": res.totalMS,
                    "llm_ttft_ms": res.ttftMS,
                    "llm_tps": res.tps,
                    "cached_prefix_tokens": res.cachedPrefixTokens,
                    "prefix_cache_hit": res.prefixCacheHit,
                ]
            }

            let cleanText = mode == "command" || preSnippetText.isEmpty
                ? preSnippetText : Prompts.applySnippets(preSnippetText, snippets: snippets)
            let releaseE2EMS = ((CFAbsoluteTimeGetCurrent() - tRelease) * 1000.0 * 10).rounded() / 10
            timings["release_e2e_ms"] = releaseE2EMS
            for (k, v) in llmInfo {
                timings[k] = v
            }

            try Task.checkCancellation()
            CrashDiagnostics.breadcrumb("sess.commit.persist")
            let histID = persist(cleanText, preSnippetText: preSnippetText)
            await endASRSessionOnce()

            return DictationResult(
                historyID: histID,
                rawText: rawText,
                cleanText: cleanText,
                durationS: durationS,
                releaseE2EMS: releaseE2EMS
            )
        } catch {
            // Capture committed audio on inference errors, never on an Esc cancellation.
            if !Task.isCancelled && !(error is CancellationError) {
                timings["release_e2e_ms"] = (CFAbsoluteTimeGetCurrent() - tRelease) * 1000
                _ = persist("", preSnippetText: nil, failureStage: stage)
            }
            if !wsClosed {
                ws?.cancel(with: .goingAway, reason: nil)
            }
            if !pipelineCleanedUp {
                await pipeline?.cancel()
            }
            await endASRSessionOnce()
            throw error
        }
    }

    func cancel() async {
        isClosed = true
        isCommitting = true
        pcmPumpTask?.cancel()
        pcmPumpTask = nil
        relayTask?.cancel()
        relayTask = nil
        await pipeline?.cancel()
        ws?.cancel(with: .normalClosure, reason: nil)
        await endASRSessionOnce()
    }
}
