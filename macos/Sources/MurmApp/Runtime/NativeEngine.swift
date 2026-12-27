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
    var hasWatchdogTask: Bool { watchdogTask != nil }
    var debugASR: NativeASRSupervisor { asr }
    var debugLLM: NativeLLMService { llm }

    func setLocalLLMModel(repo: String, file: String) async {
        do {
            try MurmConfig.updateLocalLLMModel(repo: repo, file: file)
        } catch {
            let nsError = error as NSError
            fputs("NativeEngine: failed to persist local LLM model (\(nsError.domain) code \(nsError.code)).\n", stderr)
        }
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
        let hasASRTimer = config.asrIdleUnloadS > 0
        let hasLocalLLMTimer = !config.usesRemoteLLMAPI && config.llmIdleUnloadS > 0
        guard hasASRTimer || hasLocalLLMTimer else { return }

        watchdogTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let self else { return }

                // Atomic idle check + stop inside each actor prevents TOCTOU races with active sessions.
                if hasLocalLLMTimer {
                    await self.llm.stopIfIdle(olderThan: self.config.llmIdleUnloadS)
                }
                if hasASRTimer {
                    await self.asr.stopIfIdle(olderThan: self.config.asrIdleUnloadS)
                }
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
        onStatus: (@Sendable (RuntimeStatusSource, String) -> Void)? = nil,
        fallbackMode: String? = nil,
        contextBox: DeferredContextBox? = nil,
        startupTelemetry: DictationStartupTelemetry? = nil,
        coldLLMGate: ColdLLMGate? = nil
    ) async throws -> NativeDictationSession {
        try Task.checkCancellation()

        let prewarmHandle = CancellablePrewarmHandle()

        return try await withTaskCancellationHandler {
            let dictRows = await store.listTermsAsync()
            let asrTerms = dictRows.map(\.term)
            let llmTerms = Prompts.formatGlossaryEntries(dictRows)
            let hotwordPrompt = Prompts.buildASRHotwordPrompt(
                terms: asrTerms,
                modelRepo: config.asrModelRepo
            )
            let normStyle = Prompts.normalizeStyle(style)

            // Pre-warm Stage-2 LLM in parallel during speech only when mode (or command fallback) needs LLM.
            // Created before `await asr.openRealtime(...)` and tracked via `CancellablePrewarmHandle` so
            // cancel/error immediately stops any pending cold launch (even while ASR handshake is blocked).
            let shouldPrewarmLLM = ColdLLMGate.modeNeedsLLM(mode)
                || (fallbackMode.map(ColdLLMGate.modeNeedsLLM) ?? false)
            var holdsLLMSession = false
            func releaseUnownedLLMSessionIfNeeded() async {
                if holdsLLMSession {
                    holdsLLMSession = false
                    await llm.endSession()
                }
            }

            // Hold an active LLM session lease across prewarm, ClausePipeline, recording, and commit
            // whenever mode (or fallback) may use LLM — even if the local server is already warm.
            if shouldPrewarmLLM {
                await llm.beginSession()
                holdsLLMSession = true
                if Task.isCancelled {
                    prewarmHandle.cancel()
                    await releaseUnownedLLMSessionIfNeeded()
                    throw CancellationError()
                }
            }

            if shouldPrewarmLLM, !(await llm.isRunning) {
                let llmService = llm
                let warmTerms = llmTerms
                let gate = coldLLMGate
                let ctxBox = contextBox
                let initialMode = mode
                let fbMode = fallbackMode
                let task = Task.detached(priority: .userInitiated) {
                    if let gate {
                        let allowed = await gate.waitUntilColdLLMAllowed()
                        guard allowed, !Task.isCancelled, !gate.isCancelled else { return }
                    }
                    guard !Task.isCancelled, !(gate?.isCancelled ?? false) else { return }
                    if initialMode == "command", let ctxBox {
                        let snap = await ctxBox.resolve(timeoutSeconds: 0.5)
                        guard !Task.isCancelled, !(gate?.isCancelled ?? false) else { return }
                        let resolvedMode = snap.selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? (fbMode ?? "clean")
                            : "command"
                        guard ColdLLMGate.modeNeedsLLM(resolvedMode),
                              !Task.isCancelled,
                              !(gate?.isCancelled ?? false)
                        else { return }
                    }
                    try? await llmService.ensureStarted(
                        warmTerms: warmTerms,
                        onStatus: { msg in onStatus?(.llm, msg) },
                        coldStartGate: gate
                    )
                    onStatus?(.llm, "")
                }
                if prewarmHandle.attach(task) {
                    task.cancel()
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
                    prewarmHandle.cancel()
                    await asr.endSession()
                    await releaseUnownedLLMSessionIfNeeded()
                    throw CancellationError()
                }
                // Keep draining the mic even when the preview server fails. On release,
                // try a full decode and preserve the WAV if that also fails.
                onStatus?(.asr, "Preview unavailable · will transcribe on release")
            }

            if Task.isCancelled {
                prewarmHandle.cancel()
                ws?.cancel(with: .normalClosure, reason: nil)
                await asr.endSession()
                await releaseUnownedLLMSessionIfNeeded()
                throw CancellationError()
            }

            let pipeline: ClausePipeline?
            if mode == "clean" && useClausePipeline {
                let llmService = llm
                let termsCopy = llmTerms
                let styleCopy = normStyle
                let fallbackCtx = context
                let ctxBox = contextBox
                let gate = coldLLMGate
                pipeline = ClausePipeline(
                    cleanupFn: { clause in
                        if let gate, !(await llmService.isRunning) {
                            let allowed = await gate.waitUntilColdLLMAllowed()
                            guard allowed else { throw CancellationError() }
                        }
                        guard !Task.isCancelled, !(gate?.isCancelled ?? false) else {
                            throw CancellationError()
                        }
                        let resolvedCtx: String
                        if let ctxBox {
                            resolvedCtx = await ctxBox.resolve(timeoutSeconds: 0.5).contextSummary
                        } else {
                            resolvedCtx = fallbackCtx
                        }
                        guard !Task.isCancelled, !(gate?.isCancelled ?? false) else {
                            throw CancellationError()
                        }
                        return try await llmService.cleanup(
                            rawText: clause,
                            terms: termsCopy,
                            style: styleCopy,
                            context: resolvedCtx,
                            coldStartGate: gate
                        )
                    }
                )
            } else {
                pipeline = nil
            }

            let transferredLLMSession = holdsLLMSession
            holdsLLMSession = false
            let session = NativeDictationSession(
                config: config,
                store: store,
                asr: asr,
                llm: llm,
                ws: ws,
                asrSessionID: sessionID,
                mode: mode,
                fallbackMode: fallbackMode,
                style: normStyle,
                selectedText: selectedText,
                context: context,
                contextBox: contextBox,
                startupTelemetry: startupTelemetry,
                coldLLMGate: coldLLMGate,
                prewarmHandle: prewarmHandle,
                hotwordPrompt: hotwordPrompt,
                llmTerms: llmTerms,
                pipeline: pipeline,
                holdsLLMSession: transferredLLMSession,
                onPreview: onPreview
            )
            await session.start(pcmStream: pcmStream)
            return session
        } onCancel: {
            prewarmHandle.cancel()
        }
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
    ) async throws -> LongSessionCombineResult {
        try await LongSessionCombiner.combineDetailed(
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

        await llm.beginSession()
        do {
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
            await llm.endSession()
            return updated
        } catch {
            await llm.endSession()
            throw error
        }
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
    private let fallbackMode: String?
    private let style: String
    private let selectedText: String
    private let context: String
    private let contextBox: DeferredContextBox?
    private let startupTelemetry: DictationStartupTelemetry?
    private let coldLLMGate: ColdLLMGate?
    private let prewarmHandle: CancellablePrewarmHandle?
    private let hotwordPrompt: String
    private let llmTerms: [String]
    private let pipeline: ClausePipeline?
    private let onPreview: @Sendable (_ text: String, _ pipelinedClauses: Int) -> Void

    private var pcmBuffer = Data()
    private var wsSkipped = false
    private var isCommitting = false
    private var isClosed = false
    private var sessionEnded = false
    private var llmSessionEnded: Bool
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
        fallbackMode: String? = nil,
        style: String,
        selectedText: String,
        context: String,
        contextBox: DeferredContextBox? = nil,
        startupTelemetry: DictationStartupTelemetry? = nil,
        coldLLMGate: ColdLLMGate? = nil,
        prewarmHandle: CancellablePrewarmHandle? = nil,
        hotwordPrompt: String,
        llmTerms: [String],
        pipeline: ClausePipeline?,
        holdsLLMSession: Bool = false,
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
        self.fallbackMode = fallbackMode
        self.style = style
        self.selectedText = selectedText
        self.context = context
        self.contextBox = contextBox
        self.startupTelemetry = startupTelemetry
        self.coldLLMGate = coldLLMGate
        self.prewarmHandle = prewarmHandle
        self.hotwordPrompt = hotwordPrompt
        self.llmTerms = llmTerms
        self.pipeline = pipeline
        self.llmSessionEnded = !holdsLLMSession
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

    private func endLLMSessionOnce() async {
        guard !llmSessionEnded else { return }
        llmSessionEnded = true
        await llm.endSession()
    }

    /// Drains the finished `pcmStream`, transcribes the complete WAV audio, runs Stage-2 cleanup,
    /// and unconditionally tears down WebSocket, pipeline, and ASR active-session tracking on exit.
    func commit(startupTelemetry: DictationStartupTelemetry? = nil) async throws -> DictationResult {
        isCommitting = true
        // Always cancel any pending LLM prewarm on exit (success, short-audio abort, error, or cancel).
        defer { prewarmHandle?.cancel() }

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
            prewarmHandle?.cancel()
            await pipeline?.cancel()
            pipelineCleanedUp = true
            ws?.cancel(with: .normalClosure, reason: nil)
            wsClosed = true
            await endASRSessionOnce()
            await endLLMSessionOnce()
            return DictationResult(historyID: 0, rawText: "", cleanText: "", durationS: durationS, releaseE2EMS: 0)
        }

        // Resolve single cached context snapshot once across ClausePipeline, commit(), and history.
        // `raw` mode uses non-blocking `peek()`; `clean`/`command` resolve with bounded 500ms timeout.
        var effectiveMode = mode
        var effectiveContext = context
        var effectiveSelectedText = selectedText
        var resolvedAXMS: Double? = nil
        var resolvedAXTimedOut = false

        if let contextBox {
            if mode == "raw" {
                if let snap = contextBox.peek() {
                    effectiveContext = snap.contextSummary
                    effectiveSelectedText = snap.selectedText
                    resolvedAXMS = snap.axContextMS
                    resolvedAXTimedOut = snap.axTimedOut
                }
            } else {
                let snap = await contextBox.resolve(timeoutSeconds: 0.5)
                effectiveContext = snap.contextSummary
                effectiveSelectedText = snap.selectedText
                resolvedAXMS = snap.axContextMS
                resolvedAXTimedOut = snap.axTimedOut
            }
        }
        if effectiveMode == "command" && effectiveSelectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            effectiveMode = fallbackMode ?? "clean"
        }
        if effectiveMode == "raw" {
            prewarmHandle?.cancel()
            await endLLMSessionOnce()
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
        let telemetrySnapshot: DictationStartupTelemetry? = {
            guard var tel = startupTelemetry ?? self.startupTelemetry else { return nil }
            if let resolvedAXMS {
                tel.axContextMS = resolvedAXMS
            }
            if resolvedAXTimedOut {
                tel.axTimedOut = true
            }
            return tel
        }()
        if let telemetrySnapshot {
            for (k, v) in telemetrySnapshot.toTimingsDict() {
                timings[k] = v
            }
        } else if resolvedAXMS != nil || resolvedAXTimedOut {
            if let resolvedAXMS {
                timings["ax_context_ms"] = (resolvedAXMS * 10.0).rounded() / 10.0
            }
            if resolvedAXTimedOut {
                timings["ax_timed_out"] = true
            }
        }

        let llmModelLabel: String? = (effectiveMode == "raw") ? nil : await llm.displayModelName
        func persist(_ cleanText: String, preSnippetText: String?, failureStage: String? = nil) -> Int {
            let modeLabel = (effectiveMode == "clean" && style != "default") ? "\(effectiveMode):\(style)" : effectiveMode
            return store.recordHistory(
                source: effectiveMode == "command" ? "stream:cmd" : "stream",
                mode: modeLabel,
                durationS: durationS,
                rawText: rawText,
                cleanText: cleanText,
                timings: timings,
                asrModel: config.asrModelRepo,
                llmModel: llmModelLabel,
                context: effectiveContext,
                style: style,
                dictionary: llmTerms,
                wav: wavBytes,
                preSnippetText: preSnippetText,
                failureStage: failureStage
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
            CrashDiagnostics.breadcrumb("sess.commit.llm:\(effectiveMode)")

            if Prompts.isNoiseOrHotwordEcho(rawText) {
                prewarmHandle?.cancel()
                await pipeline?.cancel()
                pipelineCleanedUp = true
            } else if effectiveMode == "raw" {
                await pipeline?.cancel()
                pipelineCleanedUp = true
                preSnippetText = Prompts.deterministicCleanup(rawText, knownTerms: llmTerms)
            } else if effectiveMode == "command" {
                await pipeline?.cancel()
                pipelineCleanedUp = true
                if let coldLLMGate, !(await llm.isRunning) {
                    let allowed = await coldLLMGate.waitUntilColdLLMAllowed()
                    guard allowed else { throw CancellationError() }
                }
                let res = try await llm.commandRewrite(
                    selectedText: effectiveSelectedText,
                    instruction: rawText,
                    terms: llmTerms,
                    coldStartGate: coldLLMGate
                )
                preSnippetText = res.cleanText
                llmInfo = [
                    "llm_ms": res.totalMS,
                    "llm_ttft_ms": res.ttftMS,
                    "llm_tps": res.tps,
                    "cached_prefix_tokens": res.cachedPrefixTokens,
                    "prefix_cache_hit": res.prefixCacheHit,
                ]
            } else if let pipeline, effectiveMode == "clean" {
                let (cleaned, pInfo) = try await pipeline.finalize(rawText)
                pipelineCleanedUp = true
                preSnippetText = cleaned
                llmInfo = pInfo
            } else {
                await pipeline?.cancel()
                pipelineCleanedUp = true
                if let coldLLMGate, !(await llm.isRunning) {
                    let allowed = await coldLLMGate.waitUntilColdLLMAllowed()
                    guard allowed else { throw CancellationError() }
                }
                let res = try await llm.cleanup(
                    rawText: rawText,
                    terms: llmTerms,
                    style: style,
                    context: effectiveContext,
                    coldStartGate: coldLLMGate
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

            let cleanText = effectiveMode == "command" || preSnippetText.isEmpty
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
            await endLLMSessionOnce()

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
            await endLLMSessionOnce()
            throw error
        }
    }

    func cancel() async {
        isClosed = true
        isCommitting = true
        prewarmHandle?.cancel()
        pcmPumpTask?.cancel()
        pcmPumpTask = nil
        relayTask?.cancel()
        relayTask = nil
        await pipeline?.cancel()
        ws?.cancel(with: .normalClosure, reason: nil)
        await endASRSessionOnce()
        await endLLMSessionOnce()
    }
}
