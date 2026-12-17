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

    var durationSeconds: Double {
        let bytesPerSec = Double(max(1, sampleRate * channels * 2))
        return ((Double(totalPCMBytes) / bytesPerSec) * 10).rounded() / 10
    }

    func append(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        lock.withLock { state in
            guard !state.closed, let handle = state.handle else { return }
            do {
                try handle.write(contentsOf: pcm)
                state.totalPCMBytes += UInt64(pcm.count)
                state.bytesSinceHeaderSync += UInt64(pcm.count)
                if state.bytesSinceHeaderSync >= headerSyncIntervalBytes {
                    Self.patchHeaderLocked(handle: handle, pcmByteCount: state.totalPCMBytes)
                    try? handle.synchronize()
                    state.bytesSinceHeaderSync = 0
                }
            } catch {
                // Keep writer alive if a transient write error occurred.
            }
        }
    }

    func flushHeader() {
        lock.withLock { state in
            guard !state.closed, let handle = state.handle else { return }
            Self.patchHeaderLocked(handle: handle, pcmByteCount: state.totalPCMBytes)
            try? handle.synchronize()
            state.bytesSinceHeaderSync = 0
        }
    }

    func close() {
        lock.withLock { state in
            guard !state.closed else { return }
            state.closed = true
            if let handle = state.handle {
                Self.patchHeaderLocked(handle: handle, pcmByteCount: state.totalPCMBytes)
                try? handle.synchronize()
                try? handle.close()
                state.handle = nil
            }
        }
    }

    deinit {
        close()
    }

    private static func patchHeaderLocked(handle: FileHandle, pcmByteCount: UInt64) {
        let dataSize = UInt32(min(pcmByteCount, UInt64(UInt32.max - 36)))
        let riffSize = UInt32(36) &+ dataSize
        var riffLE = riffSize.littleEndian
        var dataLE = dataSize.littleEndian
        let riffBytes = withUnsafeBytes(of: &riffLE) { Data($0) }
        let dataBytes = withUnsafeBytes(of: &dataLE) { Data($0) }
        try? handle.seek(toOffset: 4)
        try? handle.write(contentsOf: riffBytes)
        try? handle.seek(toOffset: 40)
        try? handle.write(contentsOf: dataBytes)
        _ = try? handle.seekToEnd()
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

    private var record: LongRecordingRecord
    private var silenceTracker: SilenceTracker
    private var didTriggerSilenceAutoStop: Bool = false
    private var ws: URLSessionWebSocketTask?
    private var relayTask: Task<Void, Never>?
    private var pcmPumpTask: Task<Void, Never>?
    private var livePartialText: String = ""
    private var currentSegmentStartS: Double = 0
    private var nextSegmentIndex: Int = 0
    private var isPaused: Bool = false
    private var isStopping: Bool = false
    private var isClosed: Bool = false
    private var sessionEnded: Bool = false
    private var lastReconnectAttemptAt: Date = .distantPast
    private var lastElapsedEmitAt: Date = .distantPast
    private var completedWaiter: CheckedContinuation<Void, Never>?
    private var wsCompleted: Bool = false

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
        onSilenceAutoStop: (@Sendable () -> Void)? = nil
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
    }

    var sessionID: String { record.id }

    func currentRecord() -> LongRecordingRecord {
        record
    }

    /// Safe synchronous WAV close for `applicationWillTerminate`.
    nonisolated func flushWAVSync() {
        wavWriter.close()
    }

    func start(pcmStream: AsyncStream<Data>) async {
        await store.upsertLongSessionAsync(record)
        emitUpdate()

        if let ws {
            startRelayTask(for: ws)
        }

        pcmPumpTask = Task { [weak self] in
            for await chunk in pcmStream {
                guard let self else { break }
                await self.consumePCMChunk(chunk)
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
        await store.upsertLongSessionAsync(record)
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
        await store.upsertLongSessionAsync(record)
        emitUpdate()
    }

    func updateSilenceAutoStopSeconds(_ seconds: Double) {
        silenceTracker.timeoutSeconds = max(0, seconds)
        if seconds <= 0 {
            didTriggerSilenceAutoStop = false
        }
        emitUpdate()
    }

    func updateTitle(_ title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        record.title = trimmed
        record.updatedAt = Date().timeIntervalSince1970
        await store.upsertLongSessionAsync(record)
        emitUpdate()
    }

    /// Finishes draining remaining PCM, flushes the final ASR segment, closes `audio.wav`,
    /// persists final `transcript.md` + SQLite row, and releases the ASR active session.
    func finish() async -> LongRecordingRecord {
        guard !isClosed else { return record }
        isStopping = true
        isPaused = false

        let pump = pcmPumpTask
        pcmPumpTask = nil
        if let pump {
            await awaitTaskWithTimeout(pump, timeoutSeconds: 5.0)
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

        isClosed = true
        relayTask?.cancel()
        relayTask = nil
        ws?.cancel(with: .normalClosure, reason: nil)
        ws = nil

        wavWriter.close()

        record.durationS = wavWriter.durationSeconds
        record.status = "completed"
        record.updatedAt = Date().timeIntervalSince1970
        await store.upsertLongSessionAsync(record)
        emitUpdate()
        await endASRSessionOnce()
        return record
    }

    // MARK: - Internal Streaming & Reconnect

    private func consumePCMChunk(_ chunk: Data) async {
        guard !isClosed, !chunk.isEmpty else { return }
        if isPaused { return }

        wavWriter.append(chunk)
        let elapsed = wavWriter.durationSeconds
        record.durationS = elapsed
        await asr.touchActivity()

        if !isStopping, !didTriggerSilenceAutoStop {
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

        if ws == nil, !isStopping, now.timeIntervalSince(lastReconnectAttemptAt) >= 3.0 {
            lastReconnectAttemptAt = now
            await attemptReconnect()
        }

        guard let activeWS = ws else { return }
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
            let (newWS, _) = try await asr.openRealtime(
                finalPrompt: "",
                language: nil,
                handshakeTimeoutSeconds: 10.0,
                onStatus: { [onStatus] msg in onStatus?(.asr, msg) }
            )
            guard !isClosed, !isStopping else {
                newWS.cancel(with: .normalClosure, reason: nil)
                return
            }
            onStatus?(.asr, "")
            ws = newWS
            wsCompleted = false
            currentSegmentStartS = wavWriter.durationSeconds
            startRelayTask(for: newWS)
        } catch {
            onStatus?(.asr, "Live transcript reconnecting · audio still saving")
        }
    }

    private func handleWSDisconnect() {
        let oldWS = ws
        ws = nil
        relayTask?.cancel()
        relayTask = nil
        oldWS?.cancel(with: .goingAway, reason: nil)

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

    private func persistSnapshot() async {
        await store.upsertLongSessionAsync(record)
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
        let countdown = (isPaused || isStopping || isClosed) ? nil : silenceTracker.warningRemainingSeconds()
        onUpdate(
            LongRecordingUpdate(
                record: record,
                livePartialText: livePartialText,
                elapsedSeconds: wavWriter.durationSeconds,
                silenceCountdownSeconds: countdown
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
            if let custom = title?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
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

        let (_, audioURL, markdownURL) = try store.prepareLongSessionDirectory(sessionID: newID)

        let (combinedSegments, finalDurationS, asrModel) = try await Task.detached(priority: .userInitiated) {
            var sampleRate = 16_000
            var channels = 1
            var wavWriter: StreamingWAVWriter?
            var mergedSegments: [TranscriptSegment] = []
            var nextSegID = 0
            var timelineOffsetS: Double = 0
            var detectedASR = ""

            for src in sources {
                if detectedASR.isEmpty, !src.asrModel.isEmpty {
                    detectedASR = src.asrModel
                }

                var actualAudioDurationS: Double?
                let srcAudioURL = URL(fileURLWithPath: src.audioPath)
                if let wavInfo = readWAVFormat(at: srcAudioURL) {
                    if wavWriter == nil {
                        sampleRate = wavInfo.sampleRate
                        channels = wavInfo.channels
                        wavWriter = try StreamingWAVWriter(
                            url: audioURL,
                            sampleRate: sampleRate,
                            channels: channels
                        )
                    }
                    if wavInfo.sampleRate == sampleRate, wavInfo.channels == channels, let writer = wavWriter {
                        let copiedBytes = appendWAVPayload(
                            from: srcAudioURL,
                            dataOffset: wavInfo.dataOffset,
                            dataBytes: wavInfo.dataSize,
                            to: writer
                        )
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

            wavWriter?.close()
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
            summaryText: nil,
            asrModel: asrModel,
            llmModel: nil
        )
        await store.upsertLongSessionAsync(combined)

        if deleteOriginals {
            for src in sources {
                _ = await store.deleteLongSessionAsync(id: src.id)
            }
        }
        return combined
    }

    private static func readWAVFormat(at url: URL) -> WAVHeaderInfo? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let header = try? fh.read(upToCount: 44), header.count == 44 else { return nil }
        guard String(data: header.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
              String(data: header.subdata(in: 8..<12), encoding: .ascii) == "WAVE",
              String(data: header.subdata(in: 36..<40), encoding: .ascii) == "data"
        else { return nil }

        let audioFormat = header.subdata(in: 20..<22).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
        let channels = Int(header.subdata(in: 22..<24).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian })
        let sampleRate = Int(header.subdata(in: 24..<28).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
        let bitsPerSample = header.subdata(in: 34..<36).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
        guard audioFormat == 1, bitsPerSample == 16, channels > 0, sampleRate > 0 else { return nil }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 44
        let availablePCM = fileSize > 44 ? fileSize - 44 : 0
        let headerDataSize = UInt64(header.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
        let effectiveBytes = headerDataSize > 0 ? min(headerDataSize, availablePCM) : availablePCM
        return WAVHeaderInfo(sampleRate: sampleRate, channels: channels, dataOffset: 44, dataSize: effectiveBytes)
    }

    private static func appendWAVPayload(
        from url: URL,
        dataOffset: UInt64,
        dataBytes: UInt64,
        to writer: StreamingWAVWriter
    ) -> UInt64 {
        guard dataBytes > 0, let fh = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: dataOffset)
        } catch {
            return 0
        }
        var remaining = dataBytes
        var copied: UInt64 = 0
        let chunkSize = 65_536
        while remaining > 0 {
            let toRead = Int(min(UInt64(chunkSize), remaining))
            guard let chunk = try? fh.read(upToCount: toRead), !chunk.isEmpty else { break }
            writer.append(chunk)
            copied += UInt64(chunk.count)
            remaining -= UInt64(chunk.count)
        }
        return copied
    }
}
