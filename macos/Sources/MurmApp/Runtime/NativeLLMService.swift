import Darwin
import Foundation
import os

/// Result returned by Stage-2 LLM cleanup or command rewrite.
struct LLMCleanupResult: Sendable {
    let cleanText: String
    let totalMS: Double
    let ttftMS: Double
    let tps: Double
    let cachedPrefixTokens: Int
    let prefixCacheHit: Bool
}

/// Unified Stage-2 LLM service supporting BOTH:
/// 1. Local native `llama-server` (GGUF + Metal + slot KV prefix caching)
/// 2. Optional remote OpenAI-compatible API (e.g. Gemini / OpenAI / DeepSeek / Groq)
///
/// Both backends speak the exact same `/v1/chat/completions` JSON protocol.
actor NativeLLMService {
    struct LocalEndpoint: Sendable {
        let host: String
        let port: Int
        let pid: Int32
        let modelPath: String
        let startupS: Double

        var baseURL: URL { URL(string: "http://\(host):\(port)")! }
    }

    private var config: MurmConfig
    private let modelStore: HFModelStore
    private let localSession: URLSession
    private let remoteSession: URLSession

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var childPID: Int32 = 0
    private var endpoint: LocalEndpoint?
    private var lastUsedAt: Date = .distantPast
    private var inFlightRequests: Int = 0
    private var startTask: Task<LocalEndpoint, Error>?

    // Updated synchronously right after `proc.run()` so `applicationWillTerminate` never misses a PID.
    private let livePIDs = OSAllocatedUnfairLock(initialState: (supervisor: Int32(0), child: Int32(0)))

    // Parent-death watchdog: closes `llama-server` automatically on stdin EOF (including if Murm
    // crashes with SIGABRT/SIGSEGV/SIGKILL) while forwarding llama-server's exact exit code.
    private static let supervisorScript = """
    exec 3<&0
    "$@" </dev/null >/dev/null 3<&- &
    child=$!
    printf '%s\\n' "$child"
    ( while IFS= read -r _ <&3; do :; done; kill -TERM "$child" 2>/dev/null || true; sleep 1; kill -KILL "$child" 2>/dev/null || true ) >/dev/null 2>&1 &
    watcher=$!
    exec 3<&-
    trap 'kill -TERM "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; kill -TERM "$watcher" 2>/dev/null || true; exit 0' TERM INT HUP
    wait "$child"
    rc=$?
    kill -TERM "$watcher" 2>/dev/null || true
    exit "$rc"
    """

    init(config: MurmConfig, modelStore: HFModelStore) {
        self.config = config
        self.modelStore = modelStore

        let localCfg = URLSessionConfiguration.ephemeral
        localCfg.timeoutIntervalForRequest = 120
        localCfg.timeoutIntervalForResource = 180
        localCfg.connectionProxyDictionary = [:]
        self.localSession = URLSession(configuration: localCfg)

        let remoteCfg = URLSessionConfiguration.ephemeral
        remoteCfg.timeoutIntervalForRequest = 30
        remoteCfg.timeoutIntervalForResource = 60
        self.remoteSession = URLSession(configuration: remoteCfg)
    }

    var isRemote: Bool { config.usesRemoteLLMAPI }

    var displayModelName: String { config.effectiveLLMDisplayModel }

    /// Updates the configured local GGUF model and unloads any running local server
    /// so the next Clean / Command dictation lazily loads the newly selected model.
    func updateLocalModel(repo: String, file: String) async {
        guard config.llmGGUFRepo != repo || config.llmGGUFFile != file else { return }
        config.llmGGUFRepo = repo
        config.llmGGUFFile = file
        if !isRemote {
            await stop()
        }
    }

    var isRunning: Bool {
        if isRemote { return true }
        guard let proc = process, proc.isRunning, endpoint != nil else { return false }
        return true
    }

    func idleSeconds(now: Date = Date()) -> Double {
        guard lastUsedAt != .distantPast else { return 0 }
        return max(0, now.timeIntervalSince(lastUsedAt))
    }

    /// Atomically unloads local llama-server only if idle and no completion request is in flight.
    func stopIfIdle(olderThan seconds: Double) async {
        guard !isRemote, seconds > 0, isRunning, inFlightRequests == 0, startTask == nil else { return }
        if idleSeconds() > seconds {
            await stop()
        }
    }

    func status() -> WorkerStatus {
        if isRemote {
            return WorkerStatus(
                state: "warm",
                model: "API · \(config.effectiveLLMDisplayModel)",
                pid: nil,
                port: nil,
                idle_s: 0,
                memory: ProcessMem(rss_mb: nil, footprint_mb: nil)
            )
        }
        guard isRunning, let ep = endpoint else {
            return WorkerStatus(
                state: "cold",
                model: config.effectiveLLMDisplayModel,
                pid: nil,
                port: nil,
                idle_s: nil,
                memory: ProcessMem(rss_mb: nil, footprint_mb: nil)
            )
        }
        return WorkerStatus(
            state: "warm",
            model: config.effectiveLLMDisplayModel,
            pid: Int(ep.pid),
            port: ep.port,
            idle_s: (idleSeconds() * 10).rounded() / 10,
            memory: ProcessMemory.measure(pid: ep.pid)
        )
    }

    /// Synchronous SIGTERM for `applicationWillTerminate` so llama-server (~2.5 GB) never orphans.
    nonisolated func terminateSync() {
        let pids = livePIDs.withLock { $0 }
        if pids.child > 0 {
            kill(pids.child, SIGTERM)
        }
        if pids.supervisor > 0 {
            kill(pids.supervisor, SIGTERM)
        }
    }

    // MARK: - Local llama-server Lifecycle

    func ensureStarted(
        warmTerms: [String]? = nil,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws {
        if isRemote {
            return
        }
        if isRunning {
            lastUsedAt = Date()
            return
        }
        if let existing = startTask {
            _ = try await existing.value
            return
        }

        let task = Task<LocalEndpoint, Error> {
            try await self.launchLocalServer(onStatus: onStatus)
        }
        self.startTask = task
        do {
            _ = try await task.value
            self.startTask = nil
        } catch {
            self.startTask = nil
            throw error
        }

        if let warmTerms {
            await warmPrefix(terms: warmTerms)
        }
    }

    private func launchLocalServer(onStatus: (@Sendable (String) -> Void)?) async throws -> LocalEndpoint {
        cleanupExitedProcess()
        try Task.checkCancellation()

        guard let binaryURL = config.resolveLlamaBinary() else {
            throw NSError(
                domain: "MurmLLM",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "llama-server binary not found inside Murm.app or .runtime/bin."]
            )
        }

        let ggufURL = try await modelStore.resolveGGUFFile(
            repo: config.llmGGUFRepo,
            filename: config.llmGGUFFile,
            onStatus: onStatus
        )
        try Task.checkCancellation()

        onStatus?("Loading \(config.effectiveLLMDisplayModel)…")
        let port = try pickFreeLoopbackPort()
        let t0 = CFAbsoluteTimeGetCurrent()

        let llamaArgs = [
            "-m", ggufURL.path,
            "--host", "127.0.0.1",
            "--port", String(port),
            "--ctx-size", "4096",
            "--n-gpu-layers", "99",
            "--parallel", "1",
            "--cache-ram", String(config.llmCacheRAMMB),
            "--reasoning", "off",
            "--no-webui",
            "--log-colors", "off",
        ]

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Keep stderr errors enabled (no `--log-disable`) with plain non-ANSI formatting so failures surface cleanly.
        proc.arguments = ["-c", Self.supervisorScript, "murm-llama-supervisor", binaryURL.path] + llamaArgs

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let errBuffer = StderrRingBuffer()
        errPipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
            } else {
                errBuffer.append(data)
            }
        }

        try Task.checkCancellation()
        try proc.run()
        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe
        livePIDs.withLock { $0 = (supervisor: proc.processIdentifier, child: 0) }

        let spawnedChildPID = await readChildPID(from: outPipe.fileHandleForReading, timeoutSeconds: 5.0)
        try? outPipe.fileHandleForReading.close()
        self.stdoutPipe = nil
        let effectivePID = spawnedChildPID > 0 ? spawnedChildPID : proc.processIdentifier
        self.childPID = effectivePID
        livePIDs.withLock { $0.child = effectivePID }

        let healthURL = URL(string: "http://127.0.0.1:\(port)/health")!
        let deadline = Date().addingTimeInterval(60.0)
        var ready = false

        do {
            while Date() < deadline {
                try Task.checkCancellation()
                if !proc.isRunning {
                    let tail = errBuffer.tail()
                    cleanupExitedProcess()
                    onStatus?("")
                    throw NSError(
                        domain: "MurmLLM",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "llama-server exited prematurely (code \(proc.terminationStatus))\(tail.isEmpty ? "" : ": \(tail)")"]
                    )
                }
                var req = URLRequest(url: healthURL)
                req.timeoutInterval = 1.5
                if let (_, resp) = try? await localSession.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200
                {
                    ready = true
                    break
                }
                // Propagate CancellationError instead of swallowing it with `try?`
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        } catch {
            await forceKill()
            onStatus?("")
            throw error
        }

        guard ready else {
            let tail = errBuffer.tail()
            await forceKill()
            onStatus?("")
            throw NSError(
                domain: "MurmLLM",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for llama-server /health.\(tail.isEmpty ? "" : " (\(tail))")"]
            )
        }

        let startupS = ((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded() / 1000
        let ep = LocalEndpoint(
            host: "127.0.0.1",
            port: port,
            pid: effectivePID,
            modelPath: ggufURL.path,
            startupS: startupS
        )
        self.endpoint = ep
        self.lastUsedAt = Date()
        onStatus?("")
        return ep
    }

    func stop() async {
        if let pending = startTask {
            pending.cancel()
            _ = try? await pending.value
            startTask = nil
        }
        if isRemote { return }
        await forceKill()
    }

    private func forceKill() async {
        // Closing stdin triggers the supervisor's EOF watchdog immediately.
        try? stdinPipe?.fileHandleForWriting.close()
        let targetChild = childPID
        if targetChild > 0 {
            kill(targetChild, SIGTERM)
        }
        if let proc = process, proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(2.0)
            while proc.isRunning && Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if targetChild > 0 {
                kill(targetChild, SIGKILL)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        cleanupExitedProcess()
    }

    private func cleanupExitedProcess() {
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe?.fileHandleForWriting.close()
        try? stdoutPipe?.fileHandleForReading.close()
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        childPID = 0
        endpoint = nil
        livePIDs.withLock { $0 = (supervisor: 0, child: 0) }
    }

    private func readChildPID(from handle: FileHandle, timeoutSeconds: Double) async -> Int32 {
        await withCheckedContinuation { continuation in
            let state = OSAllocatedUnfairLock(initialState: (buffer: Data(), done: false))
            let finish: @Sendable (Int32) -> Void = { pid in
                let shouldResume = state.withLock { s -> Bool in
                    if s.done { return false }
                    s.done = true
                    return true
                }
                if shouldResume {
                    handle.readabilityHandler = nil
                    continuation.resume(returning: pid)
                }
            }
            let timeoutTask = Task.detached(priority: .userInitiated) {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                finish(0)
            }
            handle.readabilityHandler = { fh in
                let chunk = fh.availableData
                if chunk.isEmpty {
                    timeoutTask.cancel()
                    let parsed: Int32 = state.withLock { s in
                        let str = String(data: s.buffer, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        return Int32(str) ?? 0
                    }
                    finish(parsed)
                    return
                }
                let maybePID: Int32? = state.withLock { s in
                    s.buffer.append(chunk)
                    guard let nl = s.buffer.firstIndex(of: 0x0A) else { return nil }
                    let str = String(data: s.buffer[..<nl], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return Int32(str) ?? 0
                }
                if let pid = maybePID {
                    timeoutTask.cancel()
                    finish(pid)
                }
            }
        }
    }

    // MARK: - Inference Operations

    /// Warms `llama-server`'s slot KV cache with the static system prompt + few-shot + glossary.
    func warmPrefix(terms: [String], style: String = "default") async {
        guard !isRemote, isRunning else { return }
        let msgs = Prompts.buildCleanupMessages(rawText: "你好", terms: terms, style: style)
        _ = try? await sendChatCompletion(messages: msgs, maxTokens: 1)
    }

    func cleanup(
        rawText: String,
        terms: [String],
        style: String = "default",
        context: String = "",
        maxTokens: Int? = nil
    ) async throws -> LLMCleanupResult {
        inFlightRequests += 1
        defer {
            inFlightRequests = max(0, inFlightRequests - 1)
            lastUsedAt = Date()
        }

        try await ensureStarted()
        let msgs = Prompts.buildCleanupMessages(
            rawText: rawText,
            terms: terms,
            style: style,
            context: context
        )
        let res = try await sendChatCompletion(
            messages: msgs,
            maxTokens: maxTokens ?? config.llmMaxTokens
        )

        var cleaned = Prompts.deterministicCleanup(res.content)
        // Never swallow a non-empty spoken utterance if the LLM outputs empty/placeholder text
        if cleaned.isEmpty {
            let fallback = Prompts.deterministicCleanup(rawText)
            if !fallback.isEmpty && !Prompts.isNoiseOrHotwordEcho(fallback) {
                cleaned = fallback
            }
        }

        return LLMCleanupResult(
            cleanText: cleaned,
            totalMS: res.totalMS,
            ttftMS: res.ttftMS,
            tps: res.tps,
            cachedPrefixTokens: res.cachedPrefixTokens,
            prefixCacheHit: res.prefixCacheHit
        )
    }

    func commandRewrite(
        selectedText: String,
        instruction: String,
        terms: [String],
        maxTokens: Int? = nil
    ) async throws -> LLMCleanupResult {
        inFlightRequests += 1
        defer {
            inFlightRequests = max(0, inFlightRequests - 1)
            lastUsedAt = Date()
        }

        try await ensureStarted()
        let msgs = Prompts.buildCommandMessages(
            selectedText: selectedText,
            instruction: instruction,
            terms: terms
        )
        let res = try await sendChatCompletion(
            messages: msgs,
            maxTokens: maxTokens ?? max(config.llmMaxTokens, 512)
        )
        let cleaned = Prompts.deterministicCleanup(res.content)
        return LLMCleanupResult(
            cleanText: cleaned,
            totalMS: res.totalMS,
            ttftMS: res.ttftMS,
            tps: res.tps,
            cachedPrefixTokens: res.cachedPrefixTokens,
            prefixCacheHit: res.prefixCacheHit
        )
    }

    func summarizeLongTranscript(
        transcript: String,
        terms: [String],
        maxTokens: Int = 1024
    ) async throws -> LLMCleanupResult {
        inFlightRequests += 1
        defer {
            inFlightRequests = max(0, inFlightRequests - 1)
            lastUsedAt = Date()
        }

        try await ensureStarted()
        let msgs = Prompts.buildLongSummaryMessages(transcript: transcript, terms: terms)
        let res = try await sendChatCompletion(messages: msgs, maxTokens: maxTokens)
        let cleaned = Prompts.deterministicCleanup(res.content)
        return LLMCleanupResult(
            cleanText: cleaned,
            totalMS: res.totalMS,
            ttftMS: res.ttftMS,
            tps: res.tps,
            cachedPrefixTokens: res.cachedPrefixTokens,
            prefixCacheHit: res.prefixCacheHit
        )
    }

    func reduceLongSummaries(
        chunkSummaries: [String],
        terms: [String],
        maxTokens: Int = 1024
    ) async throws -> LLMCleanupResult {
        inFlightRequests += 1
        defer {
            inFlightRequests = max(0, inFlightRequests - 1)
            lastUsedAt = Date()
        }

        try await ensureStarted()
        let msgs = Prompts.buildLongSummaryReduceMessages(chunkSummaries: chunkSummaries, terms: terms)
        let res = try await sendChatCompletion(messages: msgs, maxTokens: maxTokens)
        let cleaned = Prompts.deterministicCleanup(res.content)
        return LLMCleanupResult(
            cleanText: cleaned,
            totalMS: res.totalMS,
            ttftMS: res.ttftMS,
            tps: res.tps,
            cachedPrefixTokens: res.cachedPrefixTokens,
            prefixCacheHit: res.prefixCacheHit
        )
    }

    // MARK: - OpenAI-Compatible `/v1/chat/completions` Client

    private struct RawCompletionResponse {
        let content: String
        let totalMS: Double
        let ttftMS: Double
        let tps: Double
        let cachedPrefixTokens: Int
        let prefixCacheHit: Bool
    }

    private func sendChatCompletion(
        messages: [Prompts.ChatMessage],
        maxTokens: Int
    ) async throws -> RawCompletionResponse {
        let url: URL
        let activeSession: URLSession
        var payload: [String: Any] = [
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
            "temperature": 0.0,
            "max_tokens": maxTokens,
            "stream": false,
        ]

        if isRemote {
            let base = config.llmAPIBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let endpointStr = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
            guard let remoteURL = URL(string: endpointStr) else {
                throw URLError(.badURL)
            }
            url = remoteURL
            activeSession = remoteSession
            if !config.llmAPIModel.isEmpty {
                payload["model"] = config.llmAPIModel
            }
        } else {
            guard let ep = endpoint else {
                throw NSError(
                    domain: "MurmLLM",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "llama-server endpoint unavailable."]
                )
            }
            url = ep.baseURL.appendingPathComponent("v1/chat/completions")
            activeSession = localSession
            payload["model"] = config.effectiveLLMDisplayModel
            payload["cache_prompt"] = true
            payload["slot_id"] = 0
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if isRemote, !config.llmAPIKey.isEmpty {
            req.setValue("Bearer \(config.llmAPIKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let t0 = CFAbsoluteTimeGetCurrent()
        let (data, resp) = try await activeSession.data(for: req)
        let totalMS = ((CFAbsoluteTimeGetCurrent() - t0) * 1000.0 * 10).rounded() / 10
        lastUsedAt = Date()

        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let errBody = String(data: data, encoding: .utf8) ?? ""
            throw NSError(
                domain: "MurmLLM",
                code: status,
                userInfo: [NSLocalizedDescriptionKey: "LLM HTTP \(status): \(errBody.prefix(200))"]
            )
        }

        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any]
        else {
            throw NSError(
                domain: "MurmLLM",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Malformed LLM completion response."]
            )
        }

        let content = (message["content"] as? String) ?? ""
        let timings = obj["timings"] as? [String: Any]
        let promptMS = (timings?["prompt_ms"] as? Double) ?? totalMS
        let tps = (timings?["predicted_per_second"] as? Double) ?? 0.0
        let cacheN = (timings?["cache_n"] as? Int) ?? 0

        return RawCompletionResponse(
            content: content,
            totalMS: totalMS,
            ttftMS: (promptMS * 10).rounded() / 10,
            tps: (tps * 10).rounded() / 10,
            cachedPrefixTokens: cacheN,
            prefixCacheHit: cacheN > 64
        )
    }

    // MARK: - Ephemeral Port Picker

    private func pickFreeLoopbackPort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.ENFILE) }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { throw POSIXError(.EADDRINUSE) }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(fd, saPtr, &len)
            }
        }
        guard nameRes == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }
}

#if MURM_BENCH
extension NativeLLMService {
    // Inspect the actual reply before the app's fallback can mask empty output.
    func benchmark(_ messages: [Prompts.ChatMessage], limit: Int) async throws -> (String, LLMCleanupResult) {
        let r = try await sendChatCompletion(messages: messages, maxTokens: limit)
        return (r.content, LLMCleanupResult(
            cleanText: Prompts.deterministicCleanup(r.content), totalMS: r.totalMS,
            ttftMS: r.ttftMS, tps: r.tps, cachedPrefixTokens: r.cachedPrefixTokens,
            prefixCacheHit: r.prefixCacheHit))
    }
}
#endif
