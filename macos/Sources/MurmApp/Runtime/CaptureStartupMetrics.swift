import Darwin
import Foundation
import os

/// Origin of a dictation trigger, governing whether cold Stage-2 LLM launch must wait
/// for hold/double-tap disambiguation before spawning `llama-server`.
enum ColdLLMGateOrigin: Sendable, Equatable {
    /// Manual trigger (menu bar / button): immediate cold LLM access (0ms wait).
    case manual
    /// Command hotkey: holds cold LLM until `minimumHoldSeconds + holdJitterSeconds` (180ms);
    /// allows immediately on valid release (`>= 160ms`); cancels on quick tap / Esc / chord.
    case commandHotkey
    /// Ordinary dictation hotkey: holds cold LLM until `doubleTapMaxHoldSeconds + holdJitterSeconds` (300ms);
    /// on release within `doubleTapMaxHoldSeconds`, extends hold to `releasedAt + doubleTapMaxGapSeconds`;
    /// cancels synchronously on quick cancel / Esc / chord / Tap 2.
    case dictationHotkey
}

/// Thread-safe gate preventing cold Stage-2 LLM launches during short taps or double-tap windows.
/// Pure Swift (zero AppKit) so it runs in both `MurmApp` and `tests/runtime_checks.swift`.
final class ColdLLMGate: @unchecked Sendable {
    static func modeNeedsLLM(_ mode: String) -> Bool {
        mode == "clean" || mode == "command"
    }

    private struct Waiter {
        let id: UInt64
        let cont: CheckedContinuation<Void, Never>
    }

    private struct State {
        var releasedAt: Double? = nil
        var allowed: Bool
        var cancelled: Bool = false
        var holdColdUntil: Double
        var nextWaiterID: UInt64 = 0
        var waiters: [Waiter] = []
    }

    let pressAt: Double
    let origin: ColdLLMGateOrigin
    let minimumHoldSeconds: Double
    let doubleTapMaxHoldSeconds: Double
    let doubleTapMaxGapSeconds: Double
    let holdJitterSeconds: Double

    private let lock: OSAllocatedUnfairLock<State>

    init(
        pressAt: Double,
        origin: ColdLLMGateOrigin,
        minimumHoldSeconds: Double = 0.16,
        doubleTapMaxHoldSeconds: Double = 0.28,
        doubleTapMaxGapSeconds: Double = 0.44,
        holdJitterSeconds: Double = 0.02
    ) {
        self.pressAt = pressAt
        self.origin = origin
        self.minimumHoldSeconds = minimumHoldSeconds
        self.doubleTapMaxHoldSeconds = doubleTapMaxHoldSeconds
        self.doubleTapMaxGapSeconds = doubleTapMaxGapSeconds
        self.holdJitterSeconds = holdJitterSeconds

        let initialAllowed: Bool
        let initialDeadline: Double
        switch origin {
        case .manual:
            initialAllowed = true
            initialDeadline = pressAt
        case .commandHotkey:
            initialAllowed = false
            initialDeadline = pressAt + minimumHoldSeconds + holdJitterSeconds
        case .dictationHotkey:
            initialAllowed = false
            initialDeadline = pressAt + doubleTapMaxHoldSeconds + holdJitterSeconds
        }
        self.lock = OSAllocatedUnfairLock(initialState: State(allowed: initialAllowed, holdColdUntil: initialDeadline))
    }

    var isCancelled: Bool {
        lock.withLock { $0.cancelled }
    }

    var isAllowed: Bool {
        lock.withLock { $0.allowed && !$0.cancelled }
    }

    var holdColdUntilDeadline: Double {
        lock.withLock { $0.holdColdUntil }
    }

    /// Synchronously records hotkey release timestamp (callable directly from event tap / Carbon handler).
    func markReleased(at releaseTime: Double) {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock { state in
            guard !state.cancelled, !state.allowed, state.releasedAt == nil else { return [] }
            state.releasedAt = releaseTime
            switch origin {
            case .manual:
                state.allowed = true
                return Self.drainWaiters(&state)
            case .commandHotkey:
                state.allowed = true
                return Self.drainWaiters(&state)
            case .dictationHotkey:
                // Small epsilon guards IEEE 754 boundary (e.g. (pressAt + 0.28) - pressAt).
                if (releaseTime - pressAt) <= doubleTapMaxHoldSeconds + 1e-6 {
                    state.holdColdUntil = releaseTime + doubleTapMaxGapSeconds
                    return []
                } else {
                    state.allowed = true
                    return Self.drainWaiters(&state)
                }
            }
        }
        for cont in toResume {
            cont.resume()
        }
    }

    /// Synchronously cancels the gate and wakes all parked waiters returning `false`.
    func cancel() {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock { state in
            guard !state.cancelled else { return [] }
            state.cancelled = true
            state.allowed = false
            return Self.drainWaiters(&state)
        }
        for cont in toResume {
            cont.resume()
        }
    }

    /// Parks until cold LLM launch is permitted, or returns `false` if cancelled.
    /// Re-evaluates the deadline on wakeup so a release inside the double-tap window
    /// seamlessly extends the wait to `releasedAt + doubleTapMaxGapSeconds`.
    func waitUntilColdLLMAllowed(
        nowFn: @Sendable () -> Double = { CFAbsoluteTimeGetCurrent() }
    ) async -> Bool {
        enum Decision {
            case finished(Bool)
            case sleep(remaining: Double)
        }

        while true {
            if Task.isCancelled {
                return false
            }
            let decision: Decision = lock.withLock { state in
                if state.cancelled {
                    return .finished(false)
                }
                if state.allowed {
                    return .finished(true)
                }
                let now = nowFn()
                let remaining = state.holdColdUntil - now
                if remaining <= 0 {
                    state.allowed = true
                    return .finished(true)
                }
                return .sleep(remaining: remaining)
            }

            switch decision {
            case .finished(let allowed):
                return allowed
            case .sleep(let remaining):
                let waiterIDBox = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
                let timerTaskBox = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let immediateResume: Bool = lock.withLock { state in
                            if state.cancelled || state.allowed || Task.isCancelled {
                                return true
                            }
                            state.nextWaiterID &+= 1
                            let wid = state.nextWaiterID
                            waiterIDBox.withLock { $0 = wid }
                            state.waiters.append(Waiter(id: wid, cont: cont))
                            return false
                        }
                        if immediateResume {
                            cont.resume()
                            return
                        }
                        let wid = waiterIDBox.withLock { $0 }
                        guard let wid else { return }
                        let clamped = min(max(remaining, 0.0), 3600.0)
                        let nanos = UInt64(clamped * 1_000_000_000)
                        let timer = Task.detached(priority: .userInitiated) { [weak self] in
                            try? await Task.sleep(nanoseconds: nanos)
                            guard !Task.isCancelled, let self else { return }
                            self.resumeWaiter(id: wid)
                        }
                        timerTaskBox.withLock { $0 = timer }
                        if Task.isCancelled {
                            timer.cancel()
                            self.resumeWaiter(id: wid)
                        }
                    }
                } onCancel: {
                    timerTaskBox.withLock { $0?.cancel() }
                    if let wid = waiterIDBox.withLock({ $0 }) {
                        self.resumeWaiter(id: wid)
                    }
                }
                timerTaskBox.withLock {
                    $0?.cancel()
                    $0 = nil
                }
            }
        }
    }

    private func resumeWaiter(id: UInt64) {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock { state in
            guard let idx = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return state.waiters.remove(at: idx).cont
        }
        cont?.resume()
    }

    private static func drainWaiters(_ state: inout State) -> [CheckedContinuation<Void, Never>] {
        let list = state.waiters.map(\.cont)
        state.waiters.removeAll(keepingCapacity: false)
        return list
    }
}

/// Immutable snapshot captured synchronously when a hotkey press begins.
struct HotkeyPressContext: Sendable, Equatable {
    let pressedAt: Double
    let appPID: pid_t?
    let bundleID: String
    let appName: String
    let pasteboardChangeCount: Int
    let origin: ColdLLMGateOrigin
    let coldLLMGate: ColdLLMGate?

    init(
        pressedAt: Double,
        appPID: pid_t?,
        bundleID: String,
        appName: String,
        pasteboardChangeCount: Int,
        origin: ColdLLMGateOrigin,
        coldLLMGate: ColdLLMGate? = nil
    ) {
        self.pressedAt = pressedAt
        self.appPID = appPID
        self.bundleID = bundleID
        self.appName = appName
        self.pasteboardChangeCount = pasteboardChangeCount
        self.origin = origin
        self.coldLLMGate = coldLLMGate
    }

    static func == (lhs: HotkeyPressContext, rhs: HotkeyPressContext) -> Bool {
        lhs.pressedAt == rhs.pressedAt
            && lhs.appPID == rhs.appPID
            && lhs.bundleID == rhs.bundleID
            && lhs.appName == rhs.appName
            && lhs.pasteboardChangeCount == rhs.pasteboardChangeCount
            && lhs.origin == rhs.origin
            && (lhs.coldLLMGate.map(ObjectIdentifier.init) == rhs.coldLLMGate.map(ObjectIdentifier.init))
    }
}

/// Reason why microphone startup transitioned to ready (or failed with diagnostic timeout).
enum AudioReadyReason: String, Sendable, Equatable {
    case firstNonZero = "first_nonzero"
    case firstCallback = "first_callback"
    /// Diagnostic only — NEVER signals ready to callers.
    case timeoutNoAudio = "timeout_no_audio"
}

/// Tracks why a capture generation was stopped so superseding start calls never discard a drain/flush tail.
enum CaptureStopMode: Sendable, Equatable {
    case none
    case discard
    case drain
    case flush
}

/// Value snapshot describing microphone capture startup timing and leading-zero observations.
struct AudioCaptureStartReport: Sendable, Equatable {
    var deviceName: String
    var transportType: String
    var openStartedAt: Double
    var queueStartedAt: Double?
    var firstCallbackAt: Double?
    var firstNonZeroAt: Double?
    var readyAt: Double?
    var readyReason: AudioReadyReason?
    var leadingZeroSamples: Int
    var totalSamplesObserved: Int
    var sawNonZero: Bool
    var sampleRate: Int

    var leadingZeroIncomplete: Bool {
        totalSamplesObserved > 0 && !sawNonZero
    }
}

/// Atomic admission gate protecting callback enqueue vs generation deactivation.
/// Lock order is strictly `admissionLock` -> `requestLock` / `metricsLock`, and continuations
/// are NEVER resumed while holding `admissionLock`.
final class CaptureAdmissionFence: @unchecked Sendable {
    private let admissionLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    func activate(captureGen: UInt64) {
        admissionLock.withLock { $0 = captureGen }
    }

    @discardableResult
    func admitAndEnqueue(
        captureGen: UInt64,
        onEnqueue: () -> Void,
        onAccepted: () -> Void
    ) -> Bool {
        admissionLock.withLock { activeGen in
            guard activeGen == captureGen, captureGen != 0 else { return false }
            onEnqueue()
            onAccepted()
            return true
        }
    }

    @discardableResult
    func deactivate(captureGen: UInt64) -> Bool {
        admissionLock.withLock { activeGen in
            guard activeGen == captureGen else { return false }
            activeGen = 0
            return true
        }
    }

    func deactivateAny() {
        admissionLock.withLock { $0 = 0 }
    }
}

/// Serial `pcmQueue` buffer state keyed by `captureGen` and `sessionToken`.
/// Guards every append and drain against delayed callbacks or stale drains after same-sink restart.
struct CapturePCMBufferState: Sendable {
    var activeCaptureGen: UInt64 = 0
    var activePCMToken: UInt64 = 0
    var pendingPCM = Data()
    let chunkByteSize: Int

    init(chunkByteSize: Int = 3200) {
        self.chunkByteSize = chunkByteSize
    }

    mutating func resetForCapture(captureGen: UInt64, sessionToken: UInt64) {
        activeCaptureGen = captureGen
        activePCMToken = sessionToken
        pendingPCM = Data()
    }

    mutating func append(data: Data, captureGen: UInt64, sessionToken: UInt64) -> [Data] {
        guard activeCaptureGen == captureGen,
              activePCMToken == sessionToken,
              captureGen != 0,
              chunkByteSize > 0,
              !data.isEmpty
        else {
            return []
        }
        pendingPCM.append(data)
        var chunks: [Data] = []
        while pendingPCM.count >= chunkByteSize {
            chunks.append(Data(pendingPCM.prefix(chunkByteSize)))
            let remaining = pendingPCM.dropFirst(chunkByteSize)
            pendingPCM = remaining.isEmpty ? Data() : Data(remaining)
        }
        return chunks
    }

    /// Drains and clears pending PCM ONLY when `activeCaptureGen == matchingGen`.
    /// Returns `nil` if already drained or superseded by a newer generation.
    mutating func drain(matchingGen: UInt64) -> (tail: Data, token: UInt64)? {
        guard matchingGen != 0, activeCaptureGen == matchingGen else { return nil }
        let tail = Data(pendingPCM)
        let token = activePCMToken
        pendingPCM = Data()
        activeCaptureGen = 0
        activePCMToken = 0
        return (tail, token)
    }
}

/// Single stable caller-visible metrics container shared across UID fallback / retry attempts.
/// Continues accumulating `totalSamplesObserved` and `leadingZeroSamples` past readiness through final drain.
final class AudioStartupMetricsBox: @unchecked Sendable {
    private struct State {
        var activeAttemptID: UInt64 = 0
        var openStartedAt: Double
        var queueStartedAt: Double? = nil
        var deviceName: String
        var transportType: String
        var firstCallbackAt: Double? = nil
        var firstNonZeroAt: Double? = nil
        var leadingZeroSamples: Int = 0
        var totalSamplesObserved: Int = 0
        var sawNonZero: Bool = false
        var readyAt: Double? = nil
        var readyReason: AudioReadyReason? = nil
        var sampleRate: Int
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(
        openStartedAt: Double = CFAbsoluteTimeGetCurrent(),
        sampleRate: Int = 16_000,
        deviceName: String = "",
        transportType: String = "unknown"
    ) {
        self.lock = OSAllocatedUnfairLock(initialState: State(
            openStartedAt: openStartedAt,
            deviceName: deviceName,
            transportType: transportType,
            sampleRate: sampleRate
        ))
    }

    func beginAttempt(attemptID: UInt64, deviceName: String, transportType: String) {
        lock.withLock { state in
            guard attemptID >= state.activeAttemptID else { return }
            state.activeAttemptID = attemptID
            state.deviceName = deviceName
            state.transportType = transportType
            state.queueStartedAt = nil
            state.firstCallbackAt = nil
            state.firstNonZeroAt = nil
            state.leadingZeroSamples = 0
            state.totalSamplesObserved = 0
            state.sawNonZero = false
            state.readyAt = nil
            state.readyReason = nil
        }
    }

    func recordQueueStarted(attemptID: UInt64, at timestamp: Double) {
        lock.withLock { state in
            guard state.activeAttemptID == attemptID else { return }
            if state.queueStartedAt == nil {
                state.queueStartedAt = timestamp
            }
        }
    }

    /// Observes one audio buffer for `attemptID`. Returns `true` only on the transition that first
    /// observes a non-zero sample (so callers can trigger readiness once without duplicate work).
    @discardableResult
    func observeBuffer(
        attemptID: UInt64,
        sampleCount: Int,
        firstNonZeroSampleIndex: Int?,
        at timestamp: Double
    ) -> Bool {
        lock.withLock { state in
            guard state.activeAttemptID == attemptID else { return false }
            let count = max(0, sampleCount)
            if state.firstCallbackAt == nil {
                state.firstCallbackAt = timestamp
            }
            state.totalSamplesObserved += count
            if !state.sawNonZero {
                if let idx = firstNonZeroSampleIndex, idx >= 0 {
                    state.leadingZeroSamples += min(idx, count)
                    state.sawNonZero = true
                    state.firstNonZeroAt = timestamp
                    return true
                } else {
                    state.leadingZeroSamples += count
                }
            }
            return false
        }
    }

    func recordReady(attemptID: UInt64, reason: AudioReadyReason, at timestamp: Double) {
        lock.withLock { state in
            guard state.activeAttemptID == attemptID else { return }
            if reason == .timeoutNoAudio {
                // Diagnostic only — never record a readyAt timestamp.
                if state.readyReason == nil {
                    state.readyReason = .timeoutNoAudio
                }
                return
            }
            if state.readyAt == nil {
                state.readyAt = timestamp
                state.readyReason = reason
            }
        }
    }

    func snapshot() -> AudioCaptureStartReport {
        lock.withLock { state in
            AudioCaptureStartReport(
                deviceName: state.deviceName,
                transportType: state.transportType,
                openStartedAt: state.openStartedAt,
                queueStartedAt: state.queueStartedAt,
                firstCallbackAt: state.firstCallbackAt,
                firstNonZeroAt: state.firstNonZeroAt,
                readyAt: state.readyAt,
                readyReason: state.readyReason,
                leadingZeroSamples: state.leadingZeroSamples,
                totalSamplesObserved: state.totalSamplesObserved,
                sawNonZero: state.sawNonZero,
                sampleRate: state.sampleRate
            )
        }
    }
}

/// Coordinates a single outer `startAsync` call across UID fallback / retry attempts.
/// Timeout, failure and cancellation return `(won: Bool, resume: (() -> Void)?)`. Only the winner
/// may initiate teardown. Invoke any returned resume closure after releasing all locks.
final class AudioStartRequest: @unchecked Sendable {
    enum Phase {
        case opening(UInt64)
        case waitingForReadiness(UInt64)
        case settled(Result<AudioCaptureStartReport, Error>)
    }

    private struct State {
        var phase: Phase = .opening(0)
        var currentAttemptID: UInt64 = 0
        var continuation: CheckedContinuation<AudioCaptureStartReport, Error>? = nil
    }

    let openDeadline: Double
    let metricsBox: AudioStartupMetricsBox
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    static func openTimeoutError() -> NSError {
        NSError(
            domain: "MurmAudio",
            code: -4,
            userInfo: [NSLocalizedDescriptionKey: "Microphone startup timed out (CoreAudio busy)."]
        )
    }

    static func noAudioError() -> NSError {
        NSError(
            domain: "MurmAudio",
            code: -5,
            userInfo: [NSLocalizedDescriptionKey: "Microphone produced no audio."]
        )
    }

    init(openDeadline: Double, metricsBox: AudioStartupMetricsBox) {
        self.openDeadline = openDeadline
        self.metricsBox = metricsBox
    }

    /// Registers the outer continuation, returning a resume closure immediately if a terminal
    /// result was already latched prior to registration.
    func registerContinuation(
        _ continuation: CheckedContinuation<AudioCaptureStartReport, Error>
    ) -> (() -> Void)? {
        lock.withLock { state in
            if case .settled(let result) = state.phase {
                return { continuation.resume(with: result) }
            }
            state.continuation = continuation
            return nil
        }
    }

    /// Begins a new attempt with an explicit `attemptID` (returns `false` if already settled or stale).
    @discardableResult
    func beginAttempt(attemptID: UInt64, deviceName: String, transportType: String) -> Bool {
        lock.withLock { state in
            if case .settled = state.phase { return false }
            guard attemptID > state.currentAttemptID else { return false }
            state.currentAttemptID = attemptID
            state.phase = .opening(attemptID)
            metricsBox.beginAttempt(attemptID: attemptID, deviceName: deviceName, transportType: transportType)
            return true
        }
    }

    /// Allocates and begins the next sequential attempt ID (returns `nil` if already settled).
    func nextAttempt(deviceName: String, transportType: String) -> UInt64? {
        lock.withLock { state in
            if case .settled = state.phase { return nil }
            state.currentAttemptID &+= 1
            let attemptID = state.currentAttemptID
            state.phase = .opening(attemptID)
            metricsBox.beginAttempt(attemptID: attemptID, deviceName: deviceName, transportType: transportType)
            return attemptID
        }
    }

    /// Marks `AudioQueueStart` complete for `attemptID`. If a non-zero buffer was already latched
    /// during `.opening`, immediately settles `.success` and returns the resume closure.
    func markQueueStarted(attemptID: UInt64, at timestamp: Double) -> (() -> Void)? {
        lock.withLock { state in
            guard case .opening(let activeID) = state.phase, activeID == attemptID else {
                return nil
            }
            metricsBox.recordQueueStarted(attemptID: attemptID, at: timestamp)
            state.phase = .waitingForReadiness(attemptID)
            let snap = metricsBox.snapshot()
            if snap.sawNonZero {
                let readyTime = snap.firstNonZeroAt ?? timestamp
                metricsBox.recordReady(attemptID: attemptID, reason: .firstNonZero, at: readyTime)
                return Self.settleLocked(&state, result: .success(metricsBox.snapshot()))
            }
            return nil
        }
    }

    /// Records a captured buffer for `attemptID`. Continues updating `metricsBox` even after
    /// `.settled(.success)` so post-readiness samples through final drain are accurately tracked.
    func observeBuffer(
        attemptID: UInt64,
        sampleCount: Int,
        firstNonZeroSampleIndex: Int?,
        at timestamp: Double
    ) -> (() -> Void)? {
        lock.withLock { state in
            guard attemptID == state.currentAttemptID else { return nil }
            if case .settled(.failure) = state.phase {
                return nil
            }
            let becameNonZero = metricsBox.observeBuffer(
                attemptID: attemptID,
                sampleCount: sampleCount,
                firstNonZeroSampleIndex: firstNonZeroSampleIndex,
                at: timestamp
            )
            if becameNonZero, case .waitingForReadiness(let activeID) = state.phase, activeID == attemptID {
                metricsBox.recordReady(attemptID: attemptID, reason: .firstNonZero, at: timestamp)
                return Self.settleLocked(&state, result: .success(metricsBox.snapshot()))
            }
            return nil
        }
    }

    /// Atomically accepts an open timeout ONLY while still in `.opening(...)`.
    /// Returns `(won: false, resume: nil)` if already waiting for readiness or settled,
    /// ensuring late open timers never tear down or invalidate a live queue.
    func onOpenTimeout(error: Error = AudioStartRequest.openTimeoutError()) -> (won: Bool, resume: (() -> Void)?) {
        lock.withLock { state in
            guard case .opening = state.phase else {
                return (false, nil)
            }
            return (true, Self.settleLocked(&state, result: .failure(error)))
        }
    }

    /// Handles readiness timeout for `attemptID`.
    /// - If at least one callback arrived (even all-zero), settles `.success` with `.firstCallback`.
    /// - If zero callbacks arrived, records diagnostic `.timeoutNoAudio` and settles `.failure`.
    func onReadinessTimeout(attemptID: UInt64, at timestamp: Double) -> (won: Bool, resume: (() -> Void)?) {
        lock.withLock { state in
            guard case .waitingForReadiness(let activeID) = state.phase, activeID == attemptID else {
                return (false, nil)
            }
            let snap = metricsBox.snapshot()
            if snap.firstCallbackAt != nil {
                if snap.sawNonZero {
                    metricsBox.recordReady(attemptID: attemptID, reason: .firstNonZero, at: snap.firstNonZeroAt ?? timestamp)
                } else {
                    metricsBox.recordReady(attemptID: attemptID, reason: .firstCallback, at: timestamp)
                }
                return (true, Self.settleLocked(&state, result: .success(metricsBox.snapshot())))
            } else {
                metricsBox.recordReady(attemptID: attemptID, reason: .timeoutNoAudio, at: timestamp)
                return (true, Self.settleLocked(&state, result: .failure(Self.noAudioError())))
            }
        }
    }

    func fail(error: Error, attemptID: UInt64? = nil) -> (won: Bool, resume: (() -> Void)?) {
        lock.withLock { state in
            if let attemptID, attemptID != state.currentAttemptID { return (false, nil) }
            if case .settled = state.phase { return (false, nil) }
            return (true, Self.settleLocked(&state, result: .failure(error)))
        }
    }

    func cancel() -> (won: Bool, resume: (() -> Void)?) {
        lock.withLock { state in
            if case .settled = state.phase { return (false, nil) }
            return (true, Self.settleLocked(&state, result: .failure(CancellationError())))
        }
    }

    var isSettled: Bool {
        lock.withLock {
            if case .settled = $0.phase { return true }
            return false
        }
    }

    var settledReport: AudioCaptureStartReport? {
        lock.withLock {
            if case .settled(.success(let report)) = $0.phase { return report }
            return nil
        }
    }

    private static func settleLocked(
        _ state: inout State,
        result: Result<AudioCaptureStartReport, Error>
    ) -> (() -> Void)? {
        state.phase = .settled(result)
        guard let cont = state.continuation else { return nil }
        state.continuation = nil
        return { cont.resume(with: result) }
    }
}

/// Flat, strictly JSON-safe startup telemetry persisted into `history.timings_json`.
struct DictationStartupTelemetry: Sendable, Equatable {
    var pressAt: Double
    var micOpenStartedAt: Double
    var captureReport: AudioCaptureStartReport?
    var axContextMS: Double?
    var axTimedOut: Bool
    var hudShownAt: Double?

    init(
        pressAt: Double,
        micOpenStartedAt: Double,
        captureReport: AudioCaptureStartReport? = nil,
        axContextMS: Double? = nil,
        axTimedOut: Bool = false,
        hudShownAt: Double? = nil
    ) {
        self.pressAt = pressAt
        self.micOpenStartedAt = micOpenStartedAt
        self.captureReport = captureReport
        self.axContextMS = axContextMS
        self.axTimedOut = axTimedOut
        self.hudShownAt = hudShownAt
    }

    func toTimingsDict() -> [String: Any] {
        var dict: [String: Any] = [:]

        func putMS(_ key: String, seconds: Double) {
            let ms = seconds * 1000.0
            guard ms.isFinite else { return }
            dict[key] = (ms * 10.0).rounded() / 10.0
        }

        func putMSValue(_ key: String, ms: Double) {
            guard ms.isFinite else { return }
            dict[key] = (ms * 10.0).rounded() / 10.0
        }

        putMS("mic_open_start_ms", seconds: micOpenStartedAt - pressAt)
        if let hudShownAt {
            putMS("hud_show_ms", seconds: hudShownAt - pressAt)
        }
        if let axContextMS {
            putMSValue("ax_context_ms", ms: axContextMS)
        }
        if axTimedOut {
            dict["ax_timed_out"] = true
        }

        if let report = captureReport {
            if !report.deviceName.isEmpty {
                dict["audio_device_name"] = report.deviceName
            }
            if !report.transportType.isEmpty {
                dict["audio_transport"] = report.transportType
            }
            dict["audio_sample_rate"] = report.sampleRate
            if let qs = report.queueStartedAt {
                putMS("mic_queue_start_ms", seconds: qs - report.openStartedAt)
                putMS("press_to_queue_start_ms", seconds: qs - pressAt)
            }
            if let fc = report.firstCallbackAt {
                putMS("mic_first_callback_ms", seconds: fc - report.openStartedAt)
                putMS("press_to_first_callback_ms", seconds: fc - pressAt)
            }
            if let fnz = report.firstNonZeroAt {
                putMS("mic_first_nonzero_ms", seconds: fnz - report.openStartedAt)
                putMS("press_to_first_nonzero_ms", seconds: fnz - pressAt)
            }
            if let ra = report.readyAt {
                putMS("mic_ready_ms", seconds: ra - report.openStartedAt)
                putMS("press_to_ready_ms", seconds: ra - pressAt)
            }
            if let reason = report.readyReason {
                dict["audio_ready_reason"] = reason.rawValue
            }
            if report.totalSamplesObserved > 0 {
                dict["leading_zero_samples"] = report.leadingZeroSamples
                let leadingMS = Double(report.leadingZeroSamples) / Double(max(1, report.sampleRate)) * 1000.0
                putMSValue("leading_zero_ms", ms: leadingMS)
                dict["audio_samples_observed"] = report.totalSamplesObserved
            }
            if report.leadingZeroIncomplete {
                dict["leading_zero_incomplete"] = true
            }
        }

        return dict
    }
}

/// Outcome of a PID-bound Accessibility selected-text query.
enum AXSelectionResult: Sendable, Equatable {
    case text(String)
    case empty
    case timedOut
    case unavailable
}

/// Cached context snapshot shared across `ClausePipeline`, `commit()`, and persisted history.
struct DictationContextSnapshot: Sendable, Equatable {
    let contextSummary: String
    let selectedText: String
    let effectiveMode: String
    let axContextMS: Double?
    let axTimedOut: Bool

    init(
        contextSummary: String = "",
        selectedText: String = "",
        effectiveMode: String,
        axContextMS: Double? = nil,
        axTimedOut: Bool = false
    ) {
        self.contextSummary = contextSummary
        self.selectedText = selectedText
        self.effectiveMode = effectiveMode
        self.axContextMS = axContextMS
        self.axTimedOut = axTimedOut
    }
}

/// Non-joining one-shot asynchronous context resolver with an independent timeout task.
/// Never wraps the detached AX IPC task in `withTaskGroup`, so a wedged target app can never
/// stall dictation commit beyond `timeoutSeconds`. Caches the single winning snapshot.
final class DeferredContextBox: @unchecked Sendable {
    private struct Waiter {
        let id: UInt64
        let cont: CheckedContinuation<DictationContextSnapshot, Never>
    }

    private struct State {
        var resolved: DictationContextSnapshot? = nil
        var started: Bool = false
        var cancelled: Bool = false
        var resolverTask: Task<Void, Never>? = nil
        var nextWaiterID: UInt64 = 0
        var waiters: [Waiter] = []
    }

    private let timeoutSnapshot: DictationContextSnapshot
    private let resolver: (@Sendable () async -> DictationContextSnapshot)?
    private let lock: OSAllocatedUnfairLock<State>

    init(
        fallbackMode: String,
        defaultContextSummary: String = "",
        resolver: @escaping @Sendable () async -> DictationContextSnapshot
    ) {
        self.timeoutSnapshot = DictationContextSnapshot(
            contextSummary: defaultContextSummary,
            selectedText: "",
            effectiveMode: fallbackMode,
            axContextMS: nil,
            axTimedOut: true
        )
        self.resolver = resolver
        self.lock = OSAllocatedUnfairLock(initialState: State())
    }

    private init(immediate snapshot: DictationContextSnapshot) {
        self.timeoutSnapshot = snapshot
        self.resolver = nil
        self.lock = OSAllocatedUnfairLock(initialState: State(resolved: snapshot, started: true))
    }

    static func immediate(_ snapshot: DictationContextSnapshot) -> DeferredContextBox {
        DeferredContextBox(immediate: snapshot)
    }

    /// Non-blocking read of the cached snapshot (used by `raw` mode).
    func peek() -> DictationContextSnapshot? {
        lock.withLock { $0.resolved }
    }

    /// Eagerly kicks off the detached AX resolver without blocking the caller.
    func start() {
        let shouldStart = lock.withLock { state -> Bool in
            if state.resolved != nil || state.started || state.cancelled { return false }
            state.started = true
            return true
        }
        guard shouldStart, let resolver else { return }
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let snap = await resolver()
            self?.complete(with: snap, fromResolver: true)
        }
        let shouldCancel = lock.withLock { state -> Bool in
            if state.cancelled || state.resolved != nil {
                return true
            }
            state.resolverTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    /// Cancels the retained detached resolver task without joining it, caching `timeoutSnapshot`
    /// if no snapshot has been resolved yet, and wakes all parked waiters outside the lock.
    func cancel() {
        let (taskToCancel, toResume): (Task<Void, Never>?, [CheckedContinuation<DictationContextSnapshot, Never>]) = lock.withLock { state in
            state.cancelled = true
            let task = state.resolverTask
            state.resolverTask = nil
            if state.resolved == nil {
                state.resolved = timeoutSnapshot
            }
            let list = state.waiters.map(\.cont)
            state.waiters.removeAll(keepingCapacity: false)
            return (task, list)
        }
        taskToCancel?.cancel()
        for cont in toResume {
            cont.resume(returning: timeoutSnapshot)
        }
    }

    /// Resolves and caches a single snapshot, timing out independently after `timeoutSeconds`
    /// without joining the detached AX task.
    func resolve(timeoutSeconds: Double = 0.5) async -> DictationContextSnapshot {
        enum Entry {
            case cached(DictationContextSnapshot)
            case registered(waiterID: UInt64, shouldStartWork: Bool)
        }

        let waiterIDBox = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        let timerBox = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<DictationContextSnapshot, Never>) in
                let entry: Entry = lock.withLock { state in
                    if let cached = state.resolved {
                        return .cached(cached)
                    }
                    if state.cancelled {
                        return .cached(timeoutSnapshot)
                    }
                    state.nextWaiterID &+= 1
                    let wid = state.nextWaiterID
                    let shouldStart = !state.started
                    state.started = true
                    state.waiters.append(Waiter(id: wid, cont: cont))
                    return .registered(waiterID: wid, shouldStartWork: shouldStart)
                }

                switch entry {
                case .cached(let snap):
                    cont.resume(returning: snap)
                case .registered(let wid, let shouldStartWork):
                    waiterIDBox.withLock { $0 = wid }
                    if shouldStartWork, let resolver = self.resolver {
                        let task = Task.detached(priority: .userInitiated) { [weak self] in
                            let snap = await resolver()
                            self?.complete(with: snap, fromResolver: true)
                        }
                        let shouldCancel = lock.withLock { state -> Bool in
                            if state.cancelled || state.resolved != nil {
                                return true
                            }
                            state.resolverTask = task
                            return false
                        }
                        if shouldCancel {
                            task.cancel()
                        }
                    }
                    let clamped = min(max(timeoutSeconds, 0.0), 60.0)
                    let nanos = UInt64(clamped * 1_000_000_000)
                    let timer = Task.detached(priority: .userInitiated) { [weak self] in
                        try? await Task.sleep(nanoseconds: nanos)
                        guard !Task.isCancelled, let self else { return }
                        self.complete(with: self.timeoutSnapshot, fromResolver: false)
                    }
                    timerBox.withLock { $0 = timer }
                    if Task.isCancelled {
                        timer.cancel()
                        self.resumeSingleWaiter(id: wid, with: self.timeoutSnapshot)
                    }
                }
            }
        } onCancel: {
            timerBox.withLock { $0?.cancel() }
            if let wid = waiterIDBox.withLock({ $0 }) {
                self.resumeSingleWaiter(id: wid, with: self.lock.withLock { $0.resolved } ?? self.timeoutSnapshot)
            }
        }

        timerBox.withLock {
            $0?.cancel()
            $0 = nil
        }
        return result
    }

    private func complete(with snapshot: DictationContextSnapshot, fromResolver: Bool) {
        let (taskToCancel, toResume): (Task<Void, Never>?, [CheckedContinuation<DictationContextSnapshot, Never>]) = lock.withLock { state in
            if fromResolver {
                state.resolverTask = nil
            }
            guard state.resolved == nil else { return (nil, []) }
            state.resolved = snapshot
            let task: Task<Void, Never>?
            if fromResolver {
                task = nil
            } else {
                // Timed out or cancelled externally: cancel detached AX task without joining it.
                state.cancelled = true
                task = state.resolverTask
                state.resolverTask = nil
            }
            let list = state.waiters.map(\.cont)
            state.waiters.removeAll(keepingCapacity: false)
            return (task, list)
        }
        taskToCancel?.cancel()
        for cont in toResume {
            cont.resume(returning: snapshot)
        }
    }

    private func resumeSingleWaiter(id: UInt64, with snapshot: DictationContextSnapshot) {
        let cont: CheckedContinuation<DictationContextSnapshot, Never>? = lock.withLock { state in
            guard let idx = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return state.waiters.remove(at: idx).cont
        }
        cont?.resume(returning: snapshot)
    }
}

/// Cancellable handle for a detached Stage-2 LLM prewarm task created before ASR handshake.
final class CancellablePrewarmHandle: @unchecked Sendable {
    private struct State {
        var cancelled: Bool = false
        var task: Task<Void, Never>? = nil
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    var isCancelled: Bool {
        lock.withLock { $0.cancelled }
    }

    /// Attaches `task`. Returns `true` if the handle was already cancelled (caller should cancel `task`).
    @discardableResult
    func attach(_ task: Task<Void, Never>) -> Bool {
        lock.withLock { state in
            if state.cancelled {
                return true
            }
            state.task = task
            return false
        }
    }

    func cancel() {
        let task: Task<Void, Never>? = lock.withLock { state in
            state.cancelled = true
            let t = state.task
            state.task = nil
            return t
        }
        task?.cancel()
    }
}

/// One-shot claim paired with serial `pcmQueue` drain/flush execution so a timeout firing between
/// `pcmQueue.sync` drain and continuation resume can never drop or steal a valid tail.
final class CaptureDrainClaim: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// Executes `body` only on the single winning path (normal or timeout).
    /// Call strictly while executing on serial `pcmQueue`.
    func claimAndRun<T>(_ body: () -> T) -> T? {
        let won = lock.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
        }
        guard won else { return nil }
        return body()
    }

    var isClaimed: Bool {
        lock.withLock { $0 }
    }
}

/// Pure, AppKit-free coordinator for dictation lifecycle ownership, session creation authorization,
/// and post-drain commit/abort decisions.
struct DictationLifecycleCoordinator: Sendable {
    enum Phase: Sendable, Equatable {
        case idle
        case opening
        case recording
        case committing
        case cancelled
    }

    enum PostDrainAction: Sendable, Equatable {
        case commit(needsLateSessionCreation: Bool)
        case abortMicBusy
        case abortNoAudio
        case abortTooShort
    }

    var phase: Phase = .idle
    var activeSessionID: UInt64 = 0
    var hasSessionStartTask: Bool = false
    var hasActiveSession: Bool = false

    var activeAudioOwnerID: UInt64 = 0
    var activeDictationAudioOwnerID: UInt64? = nil
    var activeDictationSinkID: UInt64? = nil
    var activeLongSinkID: UInt64? = nil
    var lastSinkID: UInt64 = 0

    mutating func beginDictation() -> (sessionID: UInt64, sinkID: UInt64, audioOwnerID: UInt64) {
        activeSessionID &+= 1
        lastSinkID &+= 1
        activeAudioOwnerID &+= 1
        phase = .opening
        hasSessionStartTask = false
        hasActiveSession = false
        activeDictationSinkID = lastSinkID
        activeDictationAudioOwnerID = activeAudioOwnerID
        return (activeSessionID, lastSinkID, activeAudioOwnerID)
    }

    @discardableResult
    mutating func markRecording(sessionID: UInt64) -> Bool {
        guard activeSessionID == sessionID, phase == .opening else { return false }
        phase = .recording
        return true
    }

    @discardableResult
    mutating func beginCommit(sessionID: UInt64) -> Bool {
        guard activeSessionID == sessionID, phase == .opening || phase == .recording else { return false }
        phase = .committing
        return true
    }

    @discardableResult
    mutating func cancel(sessionID: UInt64) -> Bool {
        guard activeSessionID == sessionID else { return false }
        phase = .cancelled
        hasSessionStartTask = false
        hasActiveSession = false
        activeDictationSinkID = nil
        activeDictationAudioOwnerID = nil
        return true
    }

    mutating func beginLongRecording() -> (sinkID: UInt64, audioOwnerID: UInt64) {
        lastSinkID &+= 1
        activeAudioOwnerID &+= 1
        activeLongSinkID = lastSinkID
        return (lastSinkID, activeAudioOwnerID)
    }

    func ownsAudio(ownerID: UInt64?) -> Bool {
        guard let ownerID else { return false }
        return activeAudioOwnerID == ownerID
    }

    /// Authorizes ASR session creation when `onQueueStarted` fires (only during `.opening` / `.recording`).
    func authorizeQueueStartSessionCreation(sessionID: UInt64) -> Bool {
        guard activeSessionID == sessionID else { return false }
        return phase == .opening || phase == .recording
    }

    /// Authorizes late ASR session creation during `.committing` only when no session/task exists
    /// and drained audio meets `minimumBytes`.
    func authorizeCommitLateSessionCreation(
        sessionID: UInt64,
        capturedBytes: Int,
        minimumBytes: Int = 1600
    ) -> Bool {
        guard activeSessionID == sessionID, phase == .committing else { return false }
        guard !hasSessionStartTask, !hasActiveSession else { return false }
        return capturedBytes >= minimumBytes
    }

    /// Decides whether post-drain commit should proceed or abort with an explicit reason.
    func decidePostDrainAction(
        capturedBytes: Int,
        minimumBytes: Int = 1600,
        drainTimedOut: Bool,
        hasSessionOrTask: Bool
    ) -> PostDrainAction {
        if drainTimedOut && capturedBytes < minimumBytes {
            return .abortMicBusy
        }
        if capturedBytes <= 0 {
            return .abortNoAudio
        }
        if capturedBytes < minimumBytes {
            return .abortTooShort
        }
        return .commit(needsLateSessionCreation: !hasSessionOrTask)
    }
}
