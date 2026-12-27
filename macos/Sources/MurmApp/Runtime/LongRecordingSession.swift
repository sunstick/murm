import Darwin
import Foundation
import os

/// Streams 16-bit PCM chunks directly to a WAV file on disk in O(1) memory,
/// periodically patching the RIFF/data header sizes so recordings survive crashes.
final class StreamingWAVWriter: @unchecked Sendable {
    private struct State {
        var handle: FileHandle?
        var totalPCMBytes: UInt64 = 0
        var bytesSinceHeaderSync: UInt64 = 0
        var closed: Bool = false
        var lastError: Error?
    }

    let url: URL
    let sampleRate: Int
    let channels: Int
    private let headerSyncIntervalBytes: UInt64
    private let lock: OSAllocatedUnfairLock<State>

    init(
        url: URL,
        sampleRate: Int = 16_000,
        channels: Int = 1,
        headerSyncIntervalBytes: UInt64 = 160_000 // ~5s at 16kHz Int16 mono
    ) throws {
        self.url = url
        self.sampleRate = sampleRate
        self.channels = channels
        self.headerSyncIntervalBytes = headerSyncIntervalBytes

        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let header = Self.makeHeader(pcmByteCount: 0, sampleRate: sampleRate, channels: channels)
        try header.write(to: url, options: .atomic)
        let handle = try FileHandle(forUpdating: url)
        try handle.seekToEnd()
        self.lock = OSAllocatedUnfairLock(initialState: State(handle: handle))
    }

    var totalPCMBytes: UInt64 {
        lock.withLock { $0.totalPCMBytes }
    }

    var lastWriteError: Error? {
        lock.withLock { $0.lastError }
    }

    var durationSeconds: Double {
        let bytesPerSec = Double(max(1, sampleRate * channels * 2))
        return ((Double(totalPCMBytes) / bytesPerSec) * 10).rounded() / 10
    }

    func append(_ pcm: Data) {
        try? appendThrowing(pcm)
    }

    func appendThrowing(_ pcm: Data) throws {
        guard !pcm.isEmpty else { return }
        try lock.withLock { state in
            guard !state.closed, let handle = state.handle else {
                throw NSError(
                    domain: "MurmAudio",
                    code: -20,
                    userInfo: [NSLocalizedDescriptionKey: "WAV writer is already closed."]
                )
            }
            do {
                try handle.write(contentsOf: pcm)
                state.totalPCMBytes += UInt64(pcm.count)
                state.bytesSinceHeaderSync += UInt64(pcm.count)
                if state.bytesSinceHeaderSync >= headerSyncIntervalBytes {
                    state.bytesSinceHeaderSync = 0
                    try Self.patchHeaderLocked(handle: handle, pcmByteCount: state.totalPCMBytes)
                    try handle.synchronize()
                }
            } catch {
                state.lastError = error
                throw error
            }
        }
    }

    func flushHeader() {
        lock.withLock { state in
            guard !state.closed, let handle = state.handle else { return }
            do {
                try Self.patchHeaderLocked(handle: handle, pcmByteCount: state.totalPCMBytes)
                try handle.synchronize()
                state.bytesSinceHeaderSync = 0
            } catch {
                state.lastError = error
            }
        }
    }

    func close() {
        try? closeThrowing()
    }

    func closeThrowing() throws {
        try lock.withLock { state in
            guard !state.closed else {
                if let err = state.lastError { throw err }
                return
            }
            state.closed = true
            if let handle = state.handle {
                state.handle = nil
                do {
                    try Self.patchHeaderLocked(handle: handle, pcmByteCount: state.totalPCMBytes)
                    try handle.synchronize()
                    try handle.close()
                } catch {
                    try? handle.close()
                    state.lastError = state.lastError ?? error
                }
            }
            if let err = state.lastError {
                throw err
            }
        }
    }

    deinit {
        close()
    }

    /// Patches the 32-bit RIFF & data chunk sizes using POSIX `pwrite`, which writes at
    /// explicit file offsets WITHOUT modifying the FileHandle's EOF write offset.
    private static func patchHeaderLocked(handle: FileHandle, pcmByteCount: UInt64) throws {
        let dataSize = UInt32(min(pcmByteCount, UInt64(UInt32.max - 36)))
        let riffSize = UInt32(36) &+ dataSize
        var riffLE = riffSize.littleEndian
        var dataLE = dataSize.littleEndian
        let fd = handle.fileDescriptor
        try pwriteAll(fd: fd, value: &riffLE, offset: 4)
        try pwriteAll(fd: fd, value: &dataLE, offset: 40)
    }

    private static func pwriteAll(fd: Int32, value: inout UInt32, offset: off_t) throws {
        try withUnsafeBytes(of: &value) { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let rc = Darwin.pwrite(fd, base.advanced(by: written), raw.count - written, offset + off_t(written))
                if rc < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if rc == 0 {
                    throw POSIXError(.EIO)
                }
                written += rc
            }
        }
    }

    static func makeHeader(pcmByteCount: UInt64, sampleRate: Int, channels: Int) -> Data {
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate * channels * Int(bitsPerSample / 8))
        let blockAlign = UInt16(channels * Int(bitsPerSample / 8))
        let dataSize = UInt32(min(pcmByteCount, UInt64(UInt32.max - 36)))
        let riffSize = UInt32(36) &+ dataSize

        var header = Data(capacity: 44)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }
        header.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(channels))
        appendLE(UInt32(sampleRate))
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        header.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        return header
    }
}

/// Tracks sustained silence across PCM16 chunks and ASR activity so long recordings
/// can automatically stop if left unattended.
struct SilenceTracker: Sendable {
    var timeoutSeconds: Double
    let speechRMSThreshold: Float
    private(set) var silentSeconds: Double = 0

    init(timeoutSeconds: Double, speechRMSThreshold: Float = 0.015) {
        self.timeoutSeconds = max(0, timeoutSeconds)
        self.speechRMSThreshold = speechRMSThreshold
    }

    mutating func reset() {
        silentSeconds = 0
    }

    mutating func noteSpeechActivity() {
        silentSeconds = 0
    }

    /// Processes a PCM16 chunk and returns `true` when sustained silence reaches `timeoutSeconds`.
    @discardableResult
    mutating func observe(pcm16: Data, sampleRate: Int = 16_000, channels: Int = 1) -> Bool {
        let bytesPerSec = Double(max(1, sampleRate * channels * 2))
        let chunkDuration = Double(pcm16.count) / bytesPerSec
        let rms = Self.pcm16RMS(pcm16)
        if rms >= speechRMSThreshold {
            silentSeconds = 0
            return false
        }
        silentSeconds += chunkDuration
        return timeoutSeconds > 0 && silentSeconds >= timeoutSeconds
    }

    /// Remaining seconds before auto-stop when within the final warning window.
    func warningRemainingSeconds(windowSeconds: Double = 30.0) -> Int? {
        guard timeoutSeconds > 0 else { return nil }
        let effectiveWindow = min(windowSeconds, max(10.0, timeoutSeconds * 0.4))
        let remaining = timeoutSeconds - silentSeconds
        guard remaining > 0 && remaining <= effectiveWindow else { return nil }
        return Int(ceil(remaining))
    }

    static func pcm16RMS(_ data: Data) -> Float {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return 0 }
        let sumSq: Double = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return 0 }
            var acc: Double = 0
            for i in 0..<sampleCount {
                let s = Double(Int16(littleEndian: base[i])) / 32768.0
                acc += s * s
            }
            return acc
        }
        return Float(sqrt(sumSq / Double(sampleCount)))
    }
}

/// Live UI update payload emitted by `LongRecordingSession`.
struct LongRecordingUpdate: Sendable {
    let record: LongRecordingRecord
    let livePartialText: String
    let elapsedSeconds: Double
    let silenceCountdownSeconds: Int?
    let revision: UInt64
}

/// Result of attempting to rename an active `LongRecordingSession`.
enum LongSessionTitleUpdateResult: Sendable, Equatable {
    case updated(LongRecordingRecord, revision: UInt64, changed: Bool)
    case notActive
    case failed
}

/// Continuous disk-backed long recording session with real-time segmented ASR streaming.
///
/// Audio PCM streams directly to `audio.wav` (O(1) RAM) and simultaneously to `qwen3_asr_server`'s
/// `/v1/realtime` WebSocket. Every finalized segment (~25s or on pause/stop) is immediately
/// committed to SQLite and atomically written to `transcript.md`.
actor LongRecordingSession {
    private let config: MurmConfig
    private let store: MurmStore
    private let asr: NativeASRSupervisor
    private let wavWriter: StreamingWAVWriter
    private let onUpdate: @Sendable (LongRecordingUpdate) -> Void
    private let onStatus: (@Sendable (RuntimeStatusSource, String) -> Void)?
    private let onSilenceAutoStop: (@Sendable () -> Void)?
    private let openRealtimeFn: @Sendable () async throws -> URLSessionWebSocketTask
    private let persistRecordFn: @Sendable (LongRecordingRecord) async -> Bool
    private let onStoreWriteGateQueuedForTesting: (@Sendable (Int) -> Void)?

    private var record: LongRecordingRecord
    private var silenceTracker: SilenceTracker
    private var didTriggerSilenceAutoStop: Bool = false
    private var ws: URLSessionWebSocketTask?
    private var relayTask: Task<Void, Never>?
    private var diskPumpTask: Task<Void, Never>?
    private var asrPumpTask: Task<Void, Never>?
    private var asrStreamContinuation: AsyncStream<Data>.Continuation?
    private var livePartialText: String = ""
    private var currentSegmentStartS: Double = 0
    private var nextSegmentIndex: Int = 0
    private var isPaused: Bool = false
    private var isStopping: Bool = false
    private var isClosed: Bool = false
    private var sessionEnded: Bool = false
    private var didReportDiskWriteError: Bool = false
    private var lastFailureReason: String?
    private var lastReconnectAttemptAt: Date = .distantPast
    private var lastElapsedEmitAt: Date = .distantPast
    private var completedWaiter: CheckedContinuation<Void, Never>?
    private var wsCompleted: Bool = false
    private var updateRevision: UInt64 = 0
    private var storeWriteBusy: Bool = false
    private var storeWriteWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        config: MurmConfig,
        store: MurmStore,
        asr: NativeASRSupervisor,
        record: LongRecordingRecord,
        wavWriter: StreamingWAVWriter,
        ws: URLSessionWebSocketTask?,
        silenceAutoStopSeconds: Double = 0,
        onUpdate: @escaping @Sendable (LongRecordingUpdate) -> Void,
        onStatus: (@Sendable (RuntimeStatusSource, String) -> Void)? = nil,
        onSilenceAutoStop: (@Sendable () -> Void)? = nil,
        openRealtimeFn: (@Sendable () async throws -> URLSessionWebSocketTask)? = nil,
        persistRecordFn: (@Sendable (LongRecordingRecord) async -> Bool)? = nil,
        onStoreWriteGateQueuedForTesting: (@Sendable (Int) -> Void)? = nil
    ) {
        self.config = config
        self.store = store
        self.asr = asr
        self.record = record
        self.wavWriter = wavWriter
        self.ws = ws
        self.silenceTracker = SilenceTracker(timeoutSeconds: silenceAutoStopSeconds)
        self.onUpdate = onUpdate
        self.onStatus = onStatus
        self.onSilenceAutoStop = onSilenceAutoStop
        self.openRealtimeFn = openRealtimeFn ?? {
            let (socket, _) = try await asr.openRealtime(
                finalPrompt: "",
                language: nil,
                handshakeTimeoutSeconds: 10.0,
                onStatus: { msg in onStatus?(.asr, msg) }
            )
            return socket
        }
        self.persistRecordFn = persistRecordFn ?? { rec in
            await store.upsertLongSessionAsync(rec)
        }
        self.onStoreWriteGateQueuedForTesting = onStoreWriteGateQueuedForTesting
    }

    var sessionID: String { record.id }

    func currentRecord() -> LongRecordingRecord {
        record
    }

    var failureReason: String? {
        lastFailureReason
    }

    /// Safe synchronous WAV close for `applicationWillTerminate`.
    nonisolated func flushWAVSync() {
        wavWriter.close()
    }

    func start(pcmStream: AsyncStream<Data>) async {
        await withStoreWriteGate {
            guard !isClosed, !isStopping else { return }
            _ = await persistRecordFn(record)
        }
        if !isClosed {
            emitUpdate()
        }

        if let ws {
            startRelayTask(for: ws)
        }

        // Decouple ASR WebSocket streaming from disk recording: even if ASR reconnects
        // or stalls for seconds, `diskPumpTask` writes every single PCM byte straight
        // to `audio.wav` without ever waiting on network I/O.
        let (asrStream, asrCont) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(600))
        self.asrStreamContinuation = asrCont

        diskPumpTask = Task { [weak self] in
            for await chunk in pcmStream {
                guard let self else { break }
                await self.consumeDiskPCMChunk(chunk)
            }
        }

        asrPumpTask = Task { [weak self] in
            for await chunk in asrStream {
                if Task.isCancelled { break }
                guard let self else { break }
                await self.sendASRChunk(chunk)
            }
        }
    }

    func pause() async {
        guard !isClosed, !isStopping, !isPaused else { return }
        isPaused = true
        record.status = "paused"
        record.durationS = wavWriter.durationSeconds
        record.updatedAt = Date().timeIntervalSince1970
        wavWriter.flushHeader()

        if let ws {
            try? await NativeASRSupervisor.sendRealtimeEvent(ws: ws, type: "input_audio_buffer.commit")
        }
        // Re-check after suspension: `finish()` may have run while `sendRealtimeEvent` was in flight.
        guard !isClosed, !isStopping else { return }
        await withStoreWriteGate {
            guard !isClosed, !isStopping else { return }
            _ = await persistRecordFn(record)
        }
        guard !isClosed, !isStopping else { return }
        emitUpdate()
    }

    func resume() async {
        guard !isClosed, !isStopping, isPaused else { return }
        isPaused = false
        silenceTracker.reset()
        didTriggerSilenceAutoStop = false
        record.status = "recording"
        currentSegmentStartS = wavWriter.durationSeconds
        record.updatedAt = Date().timeIntervalSince1970
        await withStoreWriteGate {
            guard !isClosed, !isStopping else { return }
            _ = await persistRecordFn(record)
        }
        guard !isClosed, !isStopping else { return }
        emitUpdate()
    }

    func updateSilenceAutoStopSeconds(_ seconds: Double) {
        silenceTracker.timeoutSeconds = max(0, seconds)
        if seconds <= 0 {
            didTriggerSilenceAutoStop = false
        }
        guard !isClosed else { return }
        emitUpdate()
    }

    func updateTitle(_ title: String) async -> LongSessionTitleUpdateResult {
        guard !isClosed, !isStopping else { return .notActive }
        if title != record.title && LongRecordingRecord.normalizedTitle(title) == nil {
            return .failed
        }
        return await withStoreWriteGate {
            guard !isClosed, !isStopping else { return .notActive }
            if title == record.title {
                return .updated(record, revision: updateRevision, changed: false)
            }
            guard let normalized = LongRecordingRecord.normalizedTitle(title) else {
                return .failed
            }
            if normalized == record.title {
                return .updated(record, revision: updateRevision, changed: false)
            }

            // Never mutate `self.record` before persistence succeeds so concurrent reads and
            // emitted updates only ever observe committed titles.
            var candidate = record
            candidate.title = normalized
            candidate.updatedAt = max(record.updatedAt, Date().timeIntervalSince1970)
            let persisted = await persistRecordFn(candidate)
            guard persisted else {
                return .failed
            }

            record.title = normalized
            record.updatedAt = max(record.updatedAt, candidate.updatedAt)

            if (record.segments.count != candidate.segments.count
                || record.status != candidate.status
                || record.rawText != candidate.rawText)
                && !isClosed && !isStopping
            {
                _ = await persistRecordFn(record)
            }

            if !isClosed {
                emitUpdate()
            }
            return .updated(record, revision: updateRevision, changed: true)
        }
    }

    /// Finishes draining 100% of remaining PCM to disk, flushes the final ASR segment,
    /// closes `audio.wav`, persists final `transcript.md` + SQLite row, and releases ASR.
    func finish() async -> LongRecordingRecord {
        guard !isClosed else { return record }
        isStopping = true
        isPaused = false

        // 1. Drain EVERY remaining chunk from `pcmStream` to `audio.wav` (pure disk I/O, never blocked on ASR).
        let diskPump = diskPumpTask
        diskPumpTask = nil
        await diskPump?.value

        // 2. Finish the ASR queue and allow a bounded flush (cancelling if stuck in slow reconnect).
        asrStreamContinuation?.finish()
        asrStreamContinuation = nil
        let asrPump = asrPumpTask
        asrPumpTask = nil
        if let asrPump {
            await awaitTaskWithTimeout(asrPump, timeoutSeconds: 4.0)
        }

        if let activeWS = ws, !wsCompleted {
            do {
                try await NativeASRSupervisor.sendRealtimeEvent(
                    ws: activeWS,
                    type: "transcription.done",
                    timeoutSeconds: 5.0
                )
                await waitForWSCompletion(timeoutSeconds: 15.0)
            } catch {
                // Fall through and preserve whatever segments + partial text we have.
            }
        }

        // Preserve any trailing unfinalized preview text if the WS dropped before completing.
        let leftover = livePartialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !leftover.isEmpty && !Prompts.isNoiseOrHotwordEcho(leftover) {
            appendFinalSegment(leftover)
        }
        livePartialText = ""

        relayTask?.cancel()
        relayTask = nil
        ws?.cancel(with: .normalClosure, reason: nil)
        ws = nil

        var closeError: Error?
        do {
            try wavWriter.closeThrowing()
        } catch {
            closeError = error
        }

        // Acquire the store write gate so any already-accepted in-flight `updateTitle` commits
        // before final persistence and its title is preserved in `self.record`.
        await withStoreWriteGate {
            isClosed = true
            let diskError = wavWriter.lastWriteError ?? closeError
            record.durationS = wavWriter.durationSeconds
            record.status = diskError == nil ? "completed" : "failed"
            record.updatedAt = max(record.updatedAt, Date().timeIntervalSince1970)
            let persisted = await persistRecordFn(record)
            if let diskError {
                lastFailureReason = "Audio save failed: \(diskError.localizedDescription)"
            } else if !persisted {
                record.status = "failed"
                lastFailureReason = "Failed to save transcript to database or disk."
            } else {
                lastFailureReason = nil
            }
            emitUpdate()
        }
        await endASRSessionOnce()
        return record
    }

    // MARK: - Internal Streaming & Reconnect

    /// Disk-only consumer: never awaits ASR network/reconnect, never drops pre-pause audio.
    private func consumeDiskPCMChunk(_ chunk: Data) async {
        guard !isClosed, !chunk.isEmpty else { return }

        do {
            try wavWriter.appendThrowing(chunk)
        } catch {
            if !didReportDiskWriteError {
                didReportDiskWriteError = true
                lastFailureReason = "Audio save failed: \(error.localizedDescription)"
                onStatus?(.asr, "Audio write error: \(error.localizedDescription)")
            }
        }
        let elapsed = wavWriter.durationSeconds
        record.durationS = elapsed

        if !isPaused, !isStopping, !didTriggerSilenceAutoStop {
            let shouldAutoStop = silenceTracker.observe(
                pcm16: chunk,
                sampleRate: config.sampleRate,
                channels: config.channels
            )
            if shouldAutoStop {
                didTriggerSilenceAutoStop = true
                onSilenceAutoStop?()
            }
        }

        let now = Date()
        if now.timeIntervalSince(lastElapsedEmitAt) >= 0.45 {
            lastElapsedEmitAt = now
            emitUpdate()
        }

        // Hand off asynchronously to the independent ASR worker.
        _ = asrStreamContinuation?.yield(chunk)
    }

    /// Independent ASR WebSocket consumer: reconnects and sends chunks without ever stalling disk writes.
    private func sendASRChunk(_ chunk: Data) async {
        guard !isClosed, !chunk.isEmpty else { return }
        await asr.touchActivity()

        let now = Date()
        if ws == nil, !isStopping, now.timeIntervalSince(lastReconnectAttemptAt) >= 3.0 {
            lastReconnectAttemptAt = now
            await attemptReconnect()
            if ws == nil {
                // Apply cooldown from completion of the failed attempt so a 10s timeout doesn't spin immediately.
                lastReconnectAttemptAt = Date()
            }
        }

        guard !isClosed, let activeWS = ws else { return }
        do {
            try await NativeASRSupervisor.sendPCM16Chunk(
                ws: activeWS,
                pcmBytes: chunk,
                timeoutSeconds: isStopping ? 3.0 : 5.0
            )
        } catch {
            handleWSDisconnect()
        }
    }

    private func attemptReconnect() async {
        guard !isClosed, !isStopping, ws == nil else { return }
        do {
            let newWS = try await openRealtimeFn()
            guard !isClosed, !isStopping, !Task.isCancelled else {
                newWS.cancel(with: .normalClosure, reason: nil)
                return
            }
            onStatus?(.asr, "")
            ws = newWS
            wsCompleted = false
            currentSegmentStartS = wavWriter.durationSeconds
            startRelayTask(for: newWS)
        } catch {
            if !isClosed, !isStopping {
                onStatus?(.asr, "Live transcript reconnecting · audio still saving")
            }
        }
    }

    private func handleWSDisconnect() {
        let oldWS = ws
        ws = nil
        relayTask?.cancel()
        relayTask = nil
        oldWS?.cancel(with: .goingAway, reason: nil)
        guard !isClosed else {
            resolveCompletedWaiter()
            return
        }

        // Commit any visible partial text before reconnecting so we don't lose words.
        let partial = livePartialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !partial.isEmpty && !Prompts.isNoiseOrHotwordEcho(partial) {
            appendFinalSegment(partial)
            livePartialText = ""
            Task { [weak self] in
                await self?.persistSnapshot()
            }
        }
        resolveCompletedWaiter()
    }

    private func startRelayTask(for socket: URLSessionWebSocketTask) {
        relayTask?.cancel()
        relayTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let msg = try await socket.receive()
                    guard case .string(let txt) = msg,
                          let data = txt.data(using: .utf8),
                          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          let mtype = obj["type"] as? String
                    else { continue }

                    if mtype == "transcription.segment" {
                        let isFinal = (obj["is_final"] as? Bool) ?? false
                        let text = (obj["text"] as? String) ?? ""
                        await self?.handleSegment(text: text, isFinal: isFinal)
                    } else if mtype == "transcription.completed" {
                        await self?.handleWSCompleted()
                        break
                    } else if mtype == "error" {
                        await self?.handleWSDisconnect()
                        break
                    }
                } catch {
                    await self?.handleWSDisconnect()
                    break
                }
            }
        }
    }

    private func handleSegment(text: String, isFinal: Bool) async {
        guard !isClosed else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && !Prompts.isNoiseOrHotwordEcho(trimmed) {
            silenceTracker.noteSpeechActivity()
        }
        if !isFinal {
            if livePartialText != trimmed {
                livePartialText = trimmed
                emitUpdate()
            }
            return
        }

        livePartialText = ""
        if !trimmed.isEmpty && !Prompts.isNoiseOrHotwordEcho(trimmed) {
            appendFinalSegment(trimmed)
        } else {
            currentSegmentStartS = wavWriter.durationSeconds
        }
        await persistSnapshot()
        emitUpdate()
    }

    private func appendFinalSegment(_ text: String) {
        let endS = max(currentSegmentStartS, wavWriter.durationSeconds)
        let seg = TranscriptSegment(
            id: nextSegmentIndex,
            startS: currentSegmentStartS,
            endS: endS,
            text: text
        )
        nextSegmentIndex += 1
        currentSegmentStartS = endS
        record.segments.append(seg)
        record.rawText = Self.joinSegments(record.segments)
        record.durationS = endS
        record.updatedAt = Date().timeIntervalSince1970
    }

    /// Strict FIFO actor-isolated gate serializing all store writes (`start`, `pause`, `resume`,
    /// `persistSnapshot`, `updateTitle`, `finish`). Never used by `consumeDiskPCMChunk` or `sendASRChunk`.
    private func withStoreWriteGate<T>(_ body: () async -> T) async -> T {
        if storeWriteBusy {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                storeWriteWaiters.append(cont)
                onStoreWriteGateQueuedForTesting?(storeWriteWaiters.count)
            }
        } else {
            storeWriteBusy = true
        }
        defer {
            if !storeWriteWaiters.isEmpty {
                let next = storeWriteWaiters.removeFirst()
                next.resume()
            } else {
                storeWriteBusy = false
            }
        }
        return await body()
    }

    private func persistSnapshot() async {
        await withStoreWriteGate {
            guard !isClosed, !isStopping else { return }
            _ = await persistRecordFn(record)
        }
    }

    private func handleWSCompleted() {
        wsCompleted = true
        resolveCompletedWaiter()
    }

    private func awaitTaskWithTimeout(_ task: Task<Void, Never>, timeoutSeconds: Double) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable () -> Void = {
                let shouldResume = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume()
                }
            }

            let timeoutTask = Task.detached(priority: .userInitiated) {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                task.cancel()
                finish()
            }

            Task.detached(priority: .userInitiated) {
                await task.value
                timeoutTask.cancel()
                finish()
            }
        }
    }

    private func waitForWSCompletion(timeoutSeconds: Double) async {
        if wsCompleted || ws == nil { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            completedWaiter = cont
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                await self?.resolveCompletedWaiter()
            }
        }
    }

    private func resolveCompletedWaiter() {
        if let waiter = completedWaiter {
            completedWaiter = nil
            waiter.resume()
        }
    }

    private func emitUpdate() {
        updateRevision &+= 1
        let countdown = (isPaused || isStopping || isClosed) ? nil : silenceTracker.warningRemainingSeconds()
        onUpdate(
            LongRecordingUpdate(
                record: record,
                livePartialText: livePartialText,
                elapsedSeconds: wavWriter.durationSeconds,
                silenceCountdownSeconds: countdown,
                revision: updateRevision
            )
        )
    }

    private func endASRSessionOnce() async {
        guard !sessionEnded else { return }
        sessionEnded = true
        await asr.endSession()
    }

    static func joinSegments(_ segments: [TranscriptSegment]) -> String {
        let parts = segments
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard var out = parts.first else { return "" }
        for next in parts.dropFirst() {
            if let lastCh = out.last, let firstCh = next.first, lastCh.isASCII, firstCh.isASCII {
                out += " " + next
            } else {
                out += "\n" + next
            }
        }
        return out
    }
}

/// Detailed result returned when combining finished long recording sessions.
struct LongSessionCombineResult: Sendable {
    let combined: LongRecordingRecord
    let deletedOriginalIDs: [String]
}

/// Combines multiple finished long recording sessions in chronological order into a single
/// session, streaming WAV PCM payloads in O(1) RAM and offsetting segment timestamps.
enum LongSessionCombiner {
    private struct WAVHeaderInfo {
        let sampleRate: Int
        let channels: Int
        let dataOffset: UInt64
        let dataSize: UInt64
    }

    static func combine(
        store: MurmStore,
        ids: [String],
        title: String? = nil,
        deleteOriginals: Bool = false
    ) async throws -> LongRecordingRecord {
        try await combineDetailed(
            store: store,
            ids: ids,
            title: title,
            deleteOriginals: deleteOriginals
        ).combined
    }

    static func combineDetailed(
        store: MurmStore,
        ids: [String],
        title: String? = nil,
        deleteOriginals: Bool = false
    ) async throws -> LongSessionCombineResult {
        let uniqueIDs = Array(Set(ids))
        var sources: [LongRecordingRecord] = uniqueIDs.compactMap { store.getLongSession(id: $0) }
            .filter { !$0.isLive }
        guard sources.count >= 2 else {
            throw NSError(
                domain: "MurmLongSession",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "Select at least two finished sessions to combine."]
            )
        }

        // Strict chronological order (oldest first).
        sources.sort { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id < rhs.id
        }

        let now = Date()
        let idFmt = DateFormatter()
        idFmt.locale = Locale(identifier: "en_US_POSIX")
        idFmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let suffix = String(UUID().uuidString.prefix(4)).lowercased()
        let newID = "\(idFmt.string(from: now))_combined_\(suffix)"

        let resolvedTitle: String = {
            if let custom = title.flatMap(LongRecordingRecord.normalizedTitle) {
                return custom
            }
            let startFmt = DateFormatter()
            startFmt.dateFormat = "MMM d, HH:mm"
            let endFmt = DateFormatter()
            endFmt.dateFormat = "HH:mm"
            let firstDate = sources.first!.createdDate
            let lastDate = sources.last!.createdDate
            return "Combined (\(sources.count)) · \(startFmt.string(from: firstDate))–\(endFmt.string(from: lastDate))"
        }()

        let (folderURL, audioURL, markdownURL) = try store.prepareLongSessionDirectory(sessionID: newID)

        // Pre-flight validate EVERY source audio file BEFORE writing or deleting anything.
        struct ValidatedSource {
            let record: LongRecordingRecord
            let wavInfo: WAVHeaderInfo?
        }

        var expectedSampleRate: Int?
        var expectedChannels: Int?
        var validatedSources: [ValidatedSource] = []
        let fm = FileManager.default

        do {
            for src in sources {
                let srcAudioURL = URL(fileURLWithPath: src.audioPath)
                let fileExists = fm.fileExists(atPath: srcAudioURL.path)
                if fileExists {
                    guard let wavInfo = readWAVFormat(at: srcAudioURL) else {
                        throw NSError(
                            domain: "MurmLongSession",
                            code: 12,
                            userInfo: [NSLocalizedDescriptionKey: "Cannot combine: audio file for \"\(src.title)\" is unreadable or not 16-bit PCM WAV."]
                        )
                    }
                    if let sr = expectedSampleRate, let ch = expectedChannels {
                        guard wavInfo.sampleRate == sr && wavInfo.channels == ch else {
                            throw NSError(
                                domain: "MurmLongSession",
                                code: 13,
                                userInfo: [NSLocalizedDescriptionKey: "Cannot combine sessions with mismatched audio formats (\(sr) Hz/\(ch)ch vs \(wavInfo.sampleRate) Hz/\(wavInfo.channels)ch in \"\(src.title)\")."]
                            )
                        }
                    } else {
                        expectedSampleRate = wavInfo.sampleRate
                        expectedChannels = wavInfo.channels
                    }
                    validatedSources.append(ValidatedSource(record: src, wavInfo: wavInfo))
                } else if src.durationS > 0 {
                    throw NSError(
                        domain: "MurmLongSession",
                        code: 14,
                        userInfo: [NSLocalizedDescriptionKey: "Cannot combine: audio file missing for \"\(src.title)\"."]
                    )
                } else {
                    validatedSources.append(ValidatedSource(record: src, wavInfo: nil))
                }
            }

            let (combinedSegments, finalDurationS, asrModel) = try await Task.detached(priority: .userInitiated) {
                let sampleRate = expectedSampleRate ?? 16_000
                let channels = expectedChannels ?? 1
                var wavWriter: StreamingWAVWriter?
                var mergedSegments: [TranscriptSegment] = []
                var nextSegID = 0
                var timelineOffsetS: Double = 0
                var detectedASR = ""
                var expectedPCMBytes: UInt64 = 0

                for item in validatedSources {
                    let src = item.record
                    if detectedASR.isEmpty, !src.asrModel.isEmpty {
                        detectedASR = src.asrModel
                    }

                    var actualAudioDurationS: Double?
                    if let wavInfo = item.wavInfo {
                        let srcAudioURL = URL(fileURLWithPath: src.audioPath)
                        if wavWriter == nil {
                            wavWriter = try StreamingWAVWriter(
                                url: audioURL,
                                sampleRate: sampleRate,
                                channels: channels
                            )
                        }
                        if let writer = wavWriter {
                            let copiedBytes = try appendWAVPayloadThrowing(
                                from: srcAudioURL,
                                dataOffset: wavInfo.dataOffset,
                                dataBytes: wavInfo.dataSize,
                                to: writer
                            )
                            guard copiedBytes == wavInfo.dataSize else {
                                throw NSError(
                                    domain: "MurmLongSession",
                                    code: 15,
                                    userInfo: [NSLocalizedDescriptionKey: "Incomplete audio copy for \"\(src.title)\" (\(copiedBytes) of \(wavInfo.dataSize) bytes)."]
                                )
                            }
                            expectedPCMBytes += copiedBytes
                            let bytesPerSec = Double(max(1, sampleRate * channels * 2))
                            actualAudioDurationS = Double(copiedBytes) / bytesPerSec
                        }
                    }

                    let segMaxEnd = src.segments.map(\.endS).max() ?? 0
                    let srcDuration = max(src.durationS, actualAudioDurationS ?? 0, segMaxEnd)

                    if !src.segments.isEmpty {
                        for seg in src.segments {
                            let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { continue }
                            mergedSegments.append(TranscriptSegment(
                                id: nextSegID,
                                startS: timelineOffsetS + max(0, seg.startS),
                                endS: timelineOffsetS + max(seg.startS, seg.endS),
                                text: trimmed
                            ))
                            nextSegID += 1
                        }
                    } else {
                        let trimmedRaw = src.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedRaw.isEmpty {
                            mergedSegments.append(TranscriptSegment(
                                id: nextSegID,
                                startS: timelineOffsetS,
                                endS: timelineOffsetS + max(0, srcDuration),
                                text: trimmedRaw
                            ))
                            nextSegID += 1
                        }
                    }

                    timelineOffsetS += max(0, srcDuration)
                }

                try wavWriter?.closeThrowing()

                // Verify output WAV exists and matches expected byte length on disk.
                if expectedPCMBytes > 0 {
                    let attrs = try FileManager.default.attributesOfItem(atPath: audioURL.path)
                    let actualSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                    let expectedFileSize = UInt64(44) + expectedPCMBytes
                    guard actualSize == expectedFileSize else {
                        throw NSError(
                            domain: "MurmLongSession",
                            code: 16,
                            userInfo: [NSLocalizedDescriptionKey: "Combined audio verification failed (expected \(expectedFileSize) bytes, got \(actualSize))."]
                        )
                    }
                }

                let totalDuration = ((max(timelineOffsetS, wavWriter?.durationSeconds ?? 0)) * 10).rounded() / 10
                return (mergedSegments, totalDuration, detectedASR)
            }.value

            let combinedRaw = LongRecordingSession.joinSegments(combinedSegments)
            let combined = LongRecordingRecord(
                id: newID,
                title: resolvedTitle,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970,
                durationS: finalDurationS,
                status: "completed",
                audioPath: audioURL.path,
                markdownPath: markdownURL.path,
                segments: combinedSegments,
                rawText: combinedRaw,
                cleanText: nil,
                asrModel: asrModel,
                llmModel: nil
            )

            // Commit combined session (SQLite + Markdown) and optionally delete originals atomically.
            let deletedIDs = deleteOriginals ? sources.map(\.id) : []
            try await store.commitCombinedLongSessionAsync(
                combined: combined,
                deleteOriginalIDs: deletedIDs
            )
            return LongSessionCombineResult(combined: combined, deletedOriginalIDs: deletedIDs)
        } catch {
            // Clean up any half-written combined folder; originals remain completely untouched.
            try? fm.removeItem(at: folderURL)
            throw error
        }
    }

    private static func readWAVFormat(at url: URL) -> WAVHeaderInfo? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSizeNum = attrs[.size] as? NSNumber
        else { return nil }
        let fileSize = fileSizeNum.uint64Value
        guard fileSize >= 44 else { return nil }

        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let header = try? fh.read(upToCount: 44), header.count == 44 else { return nil }
        guard String(data: header.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
              String(data: header.subdata(in: 8..<12), encoding: .ascii) == "WAVE",
              String(data: header.subdata(in: 12..<16), encoding: .ascii) == "fmt ",
              String(data: header.subdata(in: 36..<40), encoding: .ascii) == "data"
        else { return nil }

        let audioFormat = header.subdata(in: 20..<22).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
        let channels = Int(header.subdata(in: 22..<24).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian })
        let sampleRate = Int(header.subdata(in: 24..<28).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
        let bitsPerSample = header.subdata(in: 34..<36).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
        guard audioFormat == 1, bitsPerSample == 16, channels > 0, sampleRate > 0 else { return nil }

        let bytesPerFrame = UInt64(channels * 2)
        let availablePCM = fileSize - 44
        let headerDataSize = UInt64(header.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })

        // Reject truncated WAVs (header promises more bytes than exist on disk) or unaligned PCM frames.
        guard headerDataSize <= availablePCM else { return nil }
        guard headerDataSize % bytesPerFrame == 0, availablePCM % bytesPerFrame == 0 else { return nil }

        // If a crash-recovered recording appended valid aligned PCM after the last 5s header sync,
        // preserve all of `availablePCM` rather than silently truncating to the older header size.
        let effectiveBytes = max(headerDataSize, availablePCM)
        return WAVHeaderInfo(sampleRate: sampleRate, channels: channels, dataOffset: 44, dataSize: effectiveBytes)
    }

    private static func appendWAVPayloadThrowing(
        from url: URL,
        dataOffset: UInt64,
        dataBytes: UInt64,
        to writer: StreamingWAVWriter
    ) throws -> UInt64 {
        guard dataBytes > 0 else { return 0 }
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: dataOffset)
        var remaining = dataBytes
        var copied: UInt64 = 0
        let chunkSize = 65_536
        while remaining > 0 {
            let toRead = Int(min(UInt64(chunkSize), remaining))
            guard let chunk = try fh.read(upToCount: toRead), !chunk.isEmpty else { break }
            try writer.appendThrowing(chunk)
            copied += UInt64(chunk.count)
            remaining -= UInt64(chunk.count)
        }
        return copied
    }
}
