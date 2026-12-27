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
    private var activeSessions: Int = 0
    private var inFlightRequests: Int = 0
    private var startTask: Task<LocalEndpoint, Error>?
    private var generation: UInt64 = 0
    private var stopTask: Task<Void, Never>?
    private var nextStartToken: UInt64 = 0
    private var activeStartToken: UInt64 = 0
    private var startWaiters: [UUID: StartWaiterBox] = [:]

    // Updated synchronously right after `proc.run()` so `applicationWillTerminate` never misses a PID.
    private let livePIDs = OSAllocatedUnfairLock(initialState: (supervisor: Int32(0), child: Int32(0)))

    // Parent-death watchdog: closes `llama-server` automatically on stdin EOF (including if Murm
    // crashes with SIGABRT/SIGSEGV/SIGKILL) while forwarding llama-server's exact exit code.
    // Defer shutdown signals across the fork until the shell has captured the child's PID.
    static let supervisorScript = """
    trap '' PIPE
    child=""
    watcher=""
    pending=""
    cleaned=0
    cleanup() {
        trap '' TERM INT HUP
        [ "$cleaned" -eq 1 ] && return 0
        cleaned=1
        if [ -n "$watcher" ]; then
            kill -TERM "$watcher" 2>/dev/null || true
        fi
        if [ -n "$child" ]; then
            kill -TERM "$child" 2>/dev/null || true
            i=0
            while [ "$i" -lt 20 ] && kill -0 "$child" 2>/dev/null; do
                sleep 0.05
                i=$((i + 1))
            done
            if kill -0 "$child" 2>/dev/null; then
                kill -KILL "$child" 2>/dev/null || true
            fi
            wait "$child" 2>/dev/null || true
        fi
        if [ -n "$watcher" ]; then
            wait "$watcher" 2>/dev/null || true
        fi
    }
    trap 'pending=143' TERM
    trap 'pending=130' INT
    trap 'pending=129' HUP
    trap 'cleanup' EXIT
    exec 3<&0
    ( trap - PIPE; exec "$@" ) </dev/null >/dev/null 3<&- &
    child=$!
    trap 'cleanup; exit 143' TERM
    trap 'cleanup; exit 130' INT
    trap 'cleanup; exit 129' HUP
    if [ -n "$pending" ]; then
        cleanup
        exit "$pending"
    fi
    (
        trap - PIPE
        trap '' HUP
        while IFS= read -r _ <&3; do :; done
        kill -TERM "$child" 2>/dev/null || true
        i=0
        while [ "$i" -lt 20 ] && kill -0 "$child" 2>/dev/null; do
            sleep 0.05
            i=$((i + 1))
        done
        kill -KILL "$child" 2>/dev/null || true
    ) >/dev/null 2>&1 &
    watcher=$!
    exec 3<&-
    printf '%s\\n' "$child" || true
    wait "$child"
    rc=$?
    trap - EXIT TERM INT HUP
    kill -TERM "$watcher" 2>/dev/null || true
    wait "$watcher" 2>/dev/null || true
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
        guard stopTask == nil, let proc = process, proc.isRunning, endpoint != nil else { return false }
        return true
    }

    var activeSessionCount: Int { activeSessions }
    var inFlightCount: Int { inFlightRequests }
    var startWaiterCount: Int { startWaiters.count }
    var currentPIDs: (supervisor: Int32, child: Int32) {
        (supervisor: process?.processIdentifier ?? 0, child: childPID)
    }

    private var debugOnWaiterResumed: (@Sendable () async -> Void)?

    func debugSetLastUsedAt(_ date: Date) {
        lastUsedAt = date
    }

    func debugSetOnWaiterResumed(_ hook: (@Sendable () async -> Void)?) {
        debugOnWaiterResumed = hook
    }

    func beginSession() {
        activeSessions += 1
        lastUsedAt = Date()
    }

    func endSession() {
        activeSessions = max(0, activeSessions - 1)
        lastUsedAt = Date()
    }

    func idleSeconds(now: Date = Date()) -> Double {
        guard lastUsedAt != .distantPast else { return 0 }
        return max(0, now.timeIntervalSince(lastUsedAt))
    }

    /// Atomically unloads local llama-server only if idle and no session or completion request is active.
    func stopIfIdle(olderThan seconds: Double) async {
        guard !isRemote, seconds > 0, isRunning, activeSessions == 0, inFlightRequests == 0, startTask == nil, stopTask == nil else { return }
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
        if pids.supervisor > 0 && pids.supervisor != pids.child {
            kill(pids.supervisor, SIGTERM)
        }
    }

    // MARK: - Local llama-server Lifecycle

    func ensureStarted(
        warmTerms: [String]? = nil,
        onStatus: (@Sendable (String) -> Void)? = nil,
        coldStartGate: ColdLLMGate? = nil
    ) async throws {
        if isRemote {
            return
        }
        while let stopping = stopTask {
            await stopping.value
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        if isRunning {
            lastUsedAt = Date()
            return
        }
        if startTask != nil {
            let expectedGen = generation
            let token = activeStartToken
            let waiter = StartWaiterBox()
            startWaiters[waiter.id] = waiter
            try await waitForStart(token: token, waiter: waiter)
            try await validateJoinedWaiter(expectedGen: expectedGen, coldStartGate: nil)
            return
        }

        // Atomic cold-start admission inside the actor so an earlier `isRunning` probe that went
        // stale (e.g. idle unload) or a cancelled gate can never trigger an un-gated launch.
        if let coldStartGate {
            let allowed = await coldStartGate.waitUntilColdLLMAllowed()
            guard allowed, !coldStartGate.isCancelled else { throw CancellationError() }
            try Task.checkCancellation()
            while let stopping = stopTask {
                await stopping.value
                guard !coldStartGate.isCancelled else { throw CancellationError() }
                try Task.checkCancellation()
            }
            if isRemote { return }
            if isRunning {
                lastUsedAt = Date()
                return
            }
            if startTask != nil {
                let expectedGen = generation
                let token = activeStartToken
                let waiter = StartWaiterBox()
                startWaiters[waiter.id] = waiter
                try await waitForStart(token: token, waiter: waiter)
                try await validateJoinedWaiter(expectedGen: expectedGen, coldStartGate: coldStartGate)
                return
            }
        }

        let launchGen = generation
        nextStartToken &+= 1
        let token = nextStartToken
        let waiter = StartWaiterBox()
        let task = Task<LocalEndpoint, Error> {
            do {
                let ep = try await self.launchLocalServer(launchGen: launchGen, onStatus: onStatus)
                self.finishStart(token: token, result: .success(()))
                return ep
            } catch {
                self.finishStart(token: token, result: .failure(error))
                throw error
            }
        }
        self.startTask = task
        self.activeStartToken = token
        self.startWaiters = [waiter.id: waiter]

        try await waitForStart(token: token, waiter: waiter)
        try Task.checkCancellation()
        guard generation == launchGen, stopTask == nil, isRunning, let launchedEP = endpoint else {
            throw CancellationError()
        }
        lastUsedAt = Date()

        if let warmTerms, generation == launchGen, stopTask == nil, isRunning {
            await warmPrefix(terms: warmTerms)
            try Task.checkCancellation()
            guard generation == launchGen,
                  stopTask == nil,
                  isRunning,
                  let currentEP = endpoint,
                  currentEP.pid == launchedEP.pid,
                  currentEP.port == launchedEP.port
            else {
                throw CancellationError()
            }
            lastUsedAt = Date()
        }
    }

    private func validateJoinedWaiter(expectedGen: UInt64, coldStartGate: ColdLLMGate?) async throws {
        if let hook = debugOnWaiterResumed {
            await hook()
        }
        try Task.checkCancellation()
        if let coldStartGate, coldStartGate.isCancelled {
            throw CancellationError()
        }
        guard generation == expectedGen, stopTask == nil, isRunning, endpoint != nil else {
            throw CancellationError()
        }
        lastUsedAt = Date()
    }

    private func waitForStart(token: UInt64, waiter: StartWaiterBox) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                _ = waiter.attach(cont)
            }
        } onCancel: {
            waiter.finish(.failure(CancellationError()))
            Task {
                await self.cancelStartWaiter(token: token, waiterID: waiter.id)
            }
        }
    }

    private func cancelStartWaiter(token: UInt64, waiterID: UUID) {
        guard activeStartToken == token else { return }
        startWaiters.removeValue(forKey: waiterID)
        if startWaiters.isEmpty {
            _ = beginStop()
        }
    }

    private func finishStart(token: UInt64, result: Result<Void, Error>) {
        guard activeStartToken == token else { return }
        startTask = nil
        activeStartToken = 0
        let waiters = Array(startWaiters.values)
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.finish(result)
        }
    }

    private func launchLocalServer(
        launchGen: UInt64,
        onStatus: (@Sendable (String) -> Void)?
    ) async throws -> LocalEndpoint {
        cleanupExitedProcessIfNeeded(matchingGeneration: launchGen)
        guard generation == launchGen, stopTask == nil, !Task.isCancelled else {
            throw CancellationError()
        }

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
        guard generation == launchGen, stopTask == nil, !Task.isCancelled else {
            throw CancellationError()
        }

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

        guard generation == launchGen, stopTask == nil, !Task.isCancelled else {
            errPipe.fileHandleForReading.readabilityHandler = nil
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            throw CancellationError()
        }
        try proc.run()
        let supervisorPID = proc.processIdentifier
        guard generation == launchGen, stopTask == nil, !Task.isCancelled else {
            await Self.terminateDetached(
                proc: proc,
                targetChild: 0,
                inPipe: inPipe,
                outPipe: outPipe,
                errPipe: errPipe
            )
            onStatus?("")
            throw CancellationError()
        }
        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe
        livePIDs.withLock { $0 = (supervisor: supervisorPID, child: 0) }

        let spawnedChildPID = await Self.readChildPID(from: outPipe.fileHandleForReading, timeoutSeconds: 5.0)
        guard generation == launchGen, stopTask == nil, !Task.isCancelled else {
            if let owned = detachOwnedProcess(matchingGeneration: launchGen) {
                let effectiveChild = (spawnedChildPID > 0 && spawnedChildPID != owned.supervisorPID) ? spawnedChildPID : 0
                await Self.terminateDetached(
                    proc: owned.proc,
                    targetChild: effectiveChild,
                    inPipe: owned.inPipe,
                    outPipe: owned.outPipe,
                    errPipe: owned.errPipe
                )
                clearLivePIDs(supervisor: owned.supervisorPID, child: effectiveChild)
            } else {
                // `stop()` already detached `proc` (and keeps `outPipe` open until `terminateDetached` drains/closes it).
                await Self.terminateUnregisteredChild(pid: spawnedChildPID, supervisorPID: supervisorPID)
            }
            onStatus?("")
            throw CancellationError()
        }
        try? outPipe.fileHandleForReading.close()
        self.stdoutPipe = nil

        let effectivePID = spawnedChildPID > 0 ? spawnedChildPID : supervisorPID
        self.childPID = effectivePID
        livePIDs.withLock { $0.child = effectivePID }

        let healthURL = URL(string: "http://127.0.0.1:\(port)/health")!
        let deadline = Date().addingTimeInterval(60.0)
        var ready = false

        do {
            while Date() < deadline {
                guard generation == launchGen, stopTask == nil, !Task.isCancelled else {
                    throw CancellationError()
                }
                if !proc.isRunning {
                    let tail = errBuffer.tail()
                    if let owned = detachOwnedProcess(matchingGeneration: launchGen) {
                        await Self.terminateDetached(
                            proc: owned.proc,
                            targetChild: owned.childPID,
                            inPipe: owned.inPipe,
                            outPipe: owned.outPipe,
                            errPipe: owned.errPipe
                        )
                        clearLivePIDs(supervisor: owned.supervisorPID, child: owned.childPID)
                    }
                    onStatus?("")
                    if generation != launchGen || stopTask != nil || Task.isCancelled {
                        throw CancellationError()
                    }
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
                    guard generation == launchGen, stopTask == nil, !Task.isCancelled else {
                        throw CancellationError()
                    }
                    ready = true
                    break
                }
                guard generation == launchGen, stopTask == nil, !Task.isCancelled else {
                    throw CancellationError()
                }
                // Propagate CancellationError instead of swallowing it with `try?`
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        } catch {
            if let owned = detachOwnedProcess(matchingGeneration: launchGen) {
                await Self.terminateDetached(
                    proc: owned.proc,
                    targetChild: owned.childPID,
                    inPipe: owned.inPipe,
                    outPipe: owned.outPipe,
                    errPipe: owned.errPipe
                )
                clearLivePIDs(supervisor: owned.supervisorPID, child: owned.childPID)
            }
            onStatus?("")
            if generation != launchGen || stopTask != nil || error is CancellationError {
                throw CancellationError()
            }
            throw error
        }

        guard ready else {
            let tail = errBuffer.tail()
            if let owned = detachOwnedProcess(matchingGeneration: launchGen) {
                await Self.terminateDetached(
                    proc: owned.proc,
                    targetChild: owned.childPID,
                    inPipe: owned.inPipe,
                    outPipe: owned.outPipe,
                    errPipe: owned.errPipe
                )
                clearLivePIDs(supervisor: owned.supervisorPID, child: owned.childPID)
            }
            onStatus?("")
            if generation != launchGen || stopTask != nil || Task.isCancelled {
                throw CancellationError()
            }
            throw NSError(
                domain: "MurmLLM",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for llama-server /health.\(tail.isEmpty ? "" : " (\(tail))")"]
            )
        }

        guard generation == launchGen, stopTask == nil, !Task.isCancelled else {
            if let owned = detachOwnedProcess(matchingGeneration: launchGen) {
                await Self.terminateDetached(
                    proc: owned.proc,
                    targetChild: owned.childPID,
                    inPipe: owned.inPipe,
                    outPipe: owned.outPipe,
                    errPipe: owned.errPipe
                )
                clearLivePIDs(supervisor: owned.supervisorPID, child: owned.childPID)
            }
            onStatus?("")
            throw CancellationError()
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
        await beginStop().value
    }

    private func beginStop() -> Task<Void, Never> {
        if let existing = stopTask {
            return existing
        }
        generation &+= 1
        let stopGen = generation

        let waiters = Array(startWaiters.values)
        startWaiters.removeAll()
        let pendingStart = startTask
        startTask = nil
        activeStartToken = 0
        pendingStart?.cancel()
        for waiter in waiters {
            waiter.finish(.failure(CancellationError()))
        }

        if isRemote {
            let task = Task.detached(priority: .userInitiated) {
                if let pendingStart {
                    _ = try? await pendingStart.value
                }
                await self.finishStop(stopGen: stopGen, stoppedSupervisor: 0, stoppedChild: 0)
            }
            stopTask = task
            return task
        }

        let proc = process
        let inPipe = stdinPipe
        let outPipe = stdoutPipe
        let errPipe = stderrPipe
        let stoppedSupervisor = proc?.processIdentifier ?? 0
        let stoppedChild = childPID
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        childPID = 0
        endpoint = nil

        let task = Task.detached(priority: .userInitiated) {
            if let pendingStart {
                _ = try? await pendingStart.value
            }
            await Self.terminateDetached(
                proc: proc,
                targetChild: stoppedChild,
                inPipe: inPipe,
                outPipe: outPipe,
                errPipe: errPipe
            )
            await self.finishStop(
                stopGen: stopGen,
                stoppedSupervisor: stoppedSupervisor,
                stoppedChild: stoppedChild
            )
        }
        stopTask = task
        return task
    }

    private func finishStop(stopGen: UInt64, stoppedSupervisor: Int32, stoppedChild: Int32) {
        clearLivePIDs(supervisor: stoppedSupervisor, child: stoppedChild)
        if generation == stopGen {
            stopTask = nil
        }
    }

    private func detachOwnedProcess(
        matchingGeneration launchGen: UInt64
    ) -> (proc: Process?, inPipe: Pipe?, outPipe: Pipe?, errPipe: Pipe?, supervisorPID: Int32, childPID: Int32)? {
        guard generation == launchGen, stopTask == nil else { return nil }
        let proc = process
        let inPipe = stdinPipe
        let outPipe = stdoutPipe
        let errPipe = stderrPipe
        let supPID = proc?.processIdentifier ?? 0
        let child = childPID
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        childPID = 0
        endpoint = nil
        return (proc, inPipe, outPipe, errPipe, supPID, child)
    }

    private func cleanupExitedProcessIfNeeded(matchingGeneration launchGen: UInt64) {
        guard generation == launchGen, stopTask == nil else { return }
        if let proc = process, proc.isRunning { return }
        let supPID = process?.processIdentifier ?? 0
        let child = childPID
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe?.fileHandleForWriting.close()
        try? stdoutPipe?.fileHandleForReading.close()
        try? stderrPipe?.fileHandleForReading.close()
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        childPID = 0
        endpoint = nil
        clearLivePIDs(supervisor: supPID, child: child)
    }

    private func clearLivePIDs(supervisor: Int32, child: Int32) {
        livePIDs.withLock { current in
            if supervisor > 0 && current.supervisor == supervisor {
                current.supervisor = 0
            }
            if child > 0 && current.child == child {
                current.child = 0
            }
        }
    }

    private static func terminateUnregisteredChild(pid: Int32, supervisorPID: Int32) async {
        guard pid > 0, pid != supervisorPID else { return }
        await Task.detached(priority: .userInitiated) {
            if kill(pid, 0) != 0 { return }
            kill(pid, SIGTERM)
            let deadline = Date().addingTimeInterval(1.5)
            while kill(pid, 0) == 0 && Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if kill(pid, 0) == 0 {
                kill(pid, SIGKILL)
                let killDeadline = Date().addingTimeInterval(1.0)
                while kill(pid, 0) == 0 && Date() < killDeadline {
                    try? await Task.sleep(nanoseconds: 25_000_000)
                }
            }
        }.value
    }

    private static func terminateDetached(
        proc: Process?,
        targetChild: Int32,
        inPipe: Pipe?,
        outPipe: Pipe?,
        errPipe: Pipe?
    ) async {
        await Task.detached(priority: .userInitiated) {
            // Closing stdin triggers the supervisor's EOF watchdog immediately.
            try? inPipe?.fileHandleForWriting.close()
            let supPID = proc?.processIdentifier ?? 0
            var distinctChild = (targetChild > 0 && targetChild != supPID) ? targetChild : 0
            if distinctChild > 0 {
                kill(distinctChild, SIGTERM)
            }
            if let proc, proc.isRunning {
                proc.terminate()
            }
            if distinctChild == 0, let outHandle = outPipe?.fileHandleForReading {
                let latePID = await Self.readChildPID(from: outHandle, timeoutSeconds: 0.25)
                if latePID > 0 && latePID != supPID {
                    distinctChild = latePID
                    kill(distinctChild, SIGTERM)
                }
            }
            if let proc, proc.isRunning {
                let deadline = Date().addingTimeInterval(2.0)
                while proc.isRunning && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if distinctChild > 0 && kill(distinctChild, 0) == 0 {
                    kill(distinctChild, SIGKILL)
                }
                if proc.isRunning {
                    kill(supPID, SIGKILL)
                    let killDeadline = Date().addingTimeInterval(1.0)
                    while proc.isRunning && Date() < killDeadline {
                        try? await Task.sleep(nanoseconds: 25_000_000)
                    }
                }
            } else if distinctChild > 0 && kill(distinctChild, 0) == 0 {
                let deadline = Date().addingTimeInterval(1.5)
                while kill(distinctChild, 0) == 0 && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if kill(distinctChild, 0) == 0 {
                    kill(distinctChild, SIGKILL)
                    let killDeadline = Date().addingTimeInterval(1.0)
                    while kill(distinctChild, 0) == 0 && Date() < killDeadline {
                        try? await Task.sleep(nanoseconds: 25_000_000)
                    }
                }
            }
            if distinctChild > 0 && kill(distinctChild, 0) == 0 {
                let killDeadline = Date().addingTimeInterval(1.0)
                while kill(distinctChild, 0) == 0 && Date() < killDeadline {
                    try? await Task.sleep(nanoseconds: 25_000_000)
                }
            }
            stderrPipeHandlerClear(errPipe: errPipe, outPipe: outPipe)
        }.value
    }

    private static func stderrPipeHandlerClear(errPipe: Pipe?, outPipe: Pipe?) {
        errPipe?.fileHandleForReading.readabilityHandler = nil
        outPipe?.fileHandleForReading.readabilityHandler = nil
        try? outPipe?.fileHandleForReading.close()
        try? errPipe?.fileHandleForReading.close()
    }

    private static func readChildPID(from handle: FileHandle, timeoutSeconds: Double) async -> Int32 {
        let state = OSAllocatedUnfairLock(
            initialState: (
                buffer: Data(),
                done: false,
                cont: Optional<CheckedContinuation<Int32, Never>>.none,
                timeoutTask: Optional<Task<Void, Never>>.none
            )
        )
        let finish: @Sendable (Int32) -> Void = { pid in
            let (cont, timeout) = state.withLock { s -> (CheckedContinuation<Int32, Never>?, Task<Void, Never>?) in
                if s.done { return (nil, nil) }
                s.done = true
                let c = s.cont
                s.cont = nil
                let t = s.timeoutTask
                s.timeoutTask = nil
                return (c, t)
            }
            timeout?.cancel()
            if let cont {
                handle.readabilityHandler = nil
                cont.resume(returning: pid)
            }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let shouldStart = state.withLock { s -> Bool in
                    if s.done { return false }
                    s.cont = continuation
                    return true
                }
                guard shouldStart else {
                    continuation.resume(returning: 0)
                    return
                }
                if Task.isCancelled {
                    finish(0)
                    return
                }
                let timeoutTask = Task.detached(priority: .userInitiated) {
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    finish(0)
                }
                let attached = state.withLock { s -> Bool in
                    if s.done { return false }
                    s.timeoutTask = timeoutTask
                    return true
                }
                if !attached {
                    timeoutTask.cancel()
                    return
                }
                handle.readabilityHandler = { fh in
                    let chunk = fh.availableData
                    if chunk.isEmpty {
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
                        finish(pid)
                    }
                }
            }
        } onCancel: {
            finish(0)
        }
    }

    // MARK: - Inference Operations

    /// Warms `llama-server`'s slot KV cache with the static system prompt + few-shot + glossary.
    func warmPrefix(terms: [String], style: String = "default") async {
        guard !isRemote, isRunning else { return }
        inFlightRequests += 1
        defer {
            inFlightRequests = max(0, inFlightRequests - 1)
            lastUsedAt = Date()
        }
        let msgs = Prompts.buildCleanupMessages(rawText: "你好", terms: terms, style: style)
        _ = try? await sendChatCompletion(messages: msgs, maxTokens: 1)
    }

    func cleanup(
        rawText: String,
        terms: [String],
        style: String = "default",
        context: String = "",
        maxTokens: Int? = nil,
        coldStartGate: ColdLLMGate? = nil
    ) async throws -> LLMCleanupResult {
        inFlightRequests += 1
        defer {
            inFlightRequests = max(0, inFlightRequests - 1)
            lastUsedAt = Date()
        }

        try await ensureStarted(coldStartGate: coldStartGate)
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

        var cleaned = Prompts.deterministicCleanup(res.content, knownTerms: terms)
        // Never swallow a non-empty spoken utterance if the LLM outputs empty/placeholder text
        if cleaned.isEmpty {
            let fallback = Prompts.deterministicCleanup(rawText, knownTerms: terms)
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
        maxTokens: Int? = nil,
        coldStartGate: ColdLLMGate? = nil
    ) async throws -> LLMCleanupResult {
        inFlightRequests += 1
        defer {
            inFlightRequests = max(0, inFlightRequests - 1)
            lastUsedAt = Date()
        }

        try await ensureStarted(coldStartGate: coldStartGate)
        let msgs = Prompts.buildCommandMessages(
            selectedText: selectedText,
            instruction: instruction,
            terms: terms
        )
        let res = try await sendChatCompletion(
            messages: msgs,
            maxTokens: maxTokens ?? max(config.llmMaxTokens, 512)
        )
        let cleaned = Prompts.deterministicCleanup(res.content, knownTerms: terms)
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
            payload["id_slot"] = 0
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

private final class StartWaiterBox: @unchecked Sendable {
    let id = UUID()
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private struct State {
        var finished = false
        var continuation: CheckedContinuation<Void, Error>?
    }

    @discardableResult
    func attach(_ cont: CheckedContinuation<Void, Error>) -> Bool {
        let shouldResumeCancelled = lock.withLock { s -> Bool in
            if s.finished { return true }
            s.continuation = cont
            return false
        }
        if shouldResumeCancelled {
            cont.resume(throwing: CancellationError())
            return false
        }
        return true
    }

    func finish(_ result: Result<Void, Error>) {
        let cont = lock.withLock { s -> CheckedContinuation<Void, Error>? in
            if s.finished { return nil }
            s.finished = true
            let c = s.continuation
            s.continuation = nil
            return c
        }
        cont?.resume(with: result)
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
