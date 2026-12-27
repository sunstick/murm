import AudioToolbox
import CoreAudio
import Foundation
import os

/// Captures microphone audio via CoreAudio AudioQueue (input-only) and delivers 16kHz mono Int16 PCM chunks.
///
/// Using input-only `AudioQueueNewInput` instead of `AVAudioEngine` avoids creating a full-duplex
/// `CADefaultDeviceAggregate` device and avoids macOS `AUHAL` device-switch listener leaks that can
/// stall `AVAudioIOUnit_OSX::_GetHWFormat` in an infinite loop on the main thread.
final class AudioCapture: @unchecked Sendable {
    private let lifecycleQueue = DispatchQueue(label: "com.sunstick.murm.audio.lifecycle", qos: .userInitiated)
    private let pcmQueue = DispatchQueue(label: "com.sunstick.murm.audio.pcm", qos: .userInitiated)

    // Owned exclusively by serial `pcmQueue`.
    private var pcmBufferState = CapturePCMBufferState(chunkByteSize: 3200)
    private let bufferByteSize: UInt32 = 1600 // 50ms per AudioQueue buffer for responsive HUD waveform
    private let bufferCount = 4

    // Atomic admission gate preventing post-deactivation callbacks from enqueuing PCM or settling readiness.
    private let fence = CaptureAdmissionFence()

    private struct CaptureState {
        var captureGen: UInt64 = 0
        var activeSessionToken: UInt64? = nil
        var activeSession: CaptureSession? = nil
        var activeRequest: AudioStartRequest? = nil
        var stopMode: CaptureStopMode = .none
        var inFlightFlush: (gen: UInt64, sessionToken: UInt64?, task: Task<Bool, Never>)? = nil
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: CaptureState())

    // Owned by `lifecycleQueue` and tagged with `captureGen` so stale work can never tear down a newer session.
    private var lifecycleSession: (gen: UInt64, session: CaptureSession)?

    var onPCMChunk: ((Data, UInt64) -> Void)?
    var onAudioLevel: ((Float) -> Void)?

    // MARK: - Public Lifecycle

    /// Reserve the token and close predecessor admission in the controller's current MainActor turn.
    /// Only the reservation is synchronous. CoreAudio opens on `lifecycleQueue` without waiting for readiness.
    /// Waits for either first non-zero audio, first callback by `readinessTimeoutSeconds`, or fails
    /// explicitly if zero audio callbacks arrive before `readinessTimeoutSeconds` (or `timeoutSeconds`).
    @MainActor
    @discardableResult
    func startAsync(
        sessionToken: UInt64 = 0,
        timeoutSeconds: Double = 3.0,
        readinessTimeoutSeconds: Double = 0.25,
        metricsBox: AudioStartupMetricsBox? = nil,
        onQueueStarted: (@Sendable () -> Void)? = nil
    ) async throws -> AudioCaptureStartReport {
        let openStartedAt = CFAbsoluteTimeGetCurrent()
        let box = metricsBox ?? AudioStartupMetricsBox(openStartedAt: openStartedAt, sampleRate: 16_000)
        let request = AudioStartRequest(openDeadline: openStartedAt + timeoutSeconds, metricsBox: box)

        let (targetGen, prevSession, prevReq) = stateLock.withLock { state -> (UInt64, CaptureSession?, AudioStartRequest?) in
            state.captureGen &+= 1
            let gen = state.captureGen
            let oldSess = state.activeSession
            let oldReq = state.activeRequest
            state.activeSessionToken = sessionToken
            state.activeSession = nil
            state.activeRequest = request
            state.stopMode = .none
            state.inFlightFlush = nil
            return (gen, oldSess, oldReq)
        }

        fence.deactivateAny()
        prevSession?.deactivate()
        if let prevReq {
            let (won, resume) = prevReq.cancel()
            if won { resume?() }
        }

        let timerHandles = OSAllocatedUnfairLock<(open: Task<Void, Never>?, readiness: Task<Void, Never>?)>(
            initialState: (nil, nil)
        )

        let report = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AudioCaptureStartReport, Error>) in
                if let resume = request.registerContinuation(continuation) {
                    resume()
                    return
                }
                if Task.isCancelled {
                    self.cancelStartIfMatching(gen: targetGen, request: request)
                    return
                }

                let openTimeout = Task.detached(priority: .userInitiated) { [weak self] in
                    let clamped = min(max(timeoutSeconds, 0.0), 60.0)
                    try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                    guard !Task.isCancelled, let self else { return }
                    let err = AudioStartRequest.openTimeoutError()
                    let (won, resume) = request.onOpenTimeout(error: err)
                    guard won else { return }
                    self.teardownAfterRequestWon(gen: targetGen, request: request, mode: .discard)
                    resume?()
                }
                timerHandles.withLock { $0.open = openTimeout }

                lifecycleQueue.async { [weak self] in
                    guard let self else {
                        openTimeout.cancel()
                        let (won, resume) = request.cancel()
                        if won { resume?() }
                        return
                    }

                    // Validate generation BEFORE tearing down anything so stale start work
                    // can never touch a newer successor generation's session.
                    guard self.isGenerationCurrent(targetGen), !request.isSettled else {
                        openTimeout.cancel()
                        self.discardPCMIfStopModeDiscard(matchingGen: targetGen)
                        let (won, resume) = request.cancel()
                        if won { resume?() }
                        return
                    }

                    // Only tear down predecessor sessions strictly older than `targetGen`.
                    prevSession?.stopAndDispose()
                    self.teardownPredecessorLifecycleSession(olderThan: targetGen)

                    do {
                        let attemptID = try self.startWithRetryOnLifecycleQueue(
                            targetGen: targetGen,
                            sessionToken: sessionToken,
                            request: request,
                            onQueueStarted: onQueueStarted
                        )
                        openTimeout.cancel()

                        guard !request.isSettled else { return }

                        let readinessTimeout = Task.detached(priority: .userInitiated) { [weak self] in
                            let clamped = min(max(readinessTimeoutSeconds, 0.0), 10.0)
                            try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                            guard !Task.isCancelled, let self else { return }
                            let (won, resume) = request.onReadinessTimeout(
                                attemptID: attemptID,
                                at: CFAbsoluteTimeGetCurrent()
                            )
                            guard won else { return }
                            if request.settledReport == nil {
                                // timeoutNoAudio: tear down ONLY matchingGen == targetGen.
                                self.stopGeneration(targetGen, mode: .discard)
                            }
                            resume?()
                        }
                        timerHandles.withLock { $0.readiness = readinessTimeout }
                        if request.isSettled || Task.isCancelled {
                            readinessTimeout.cancel()
                        }
                    } catch {
                        openTimeout.cancel()
                        self.discardPCMIfStopModeDiscard(matchingGen: targetGen)
                        if error is CancellationError {
                            self.cancelStartIfMatching(gen: targetGen, request: request)
                        } else {
                            self.failStartIfMatching(gen: targetGen, request: request, error: error)
                        }
                    }
                }
            }
        } onCancel: {
            timerHandles.withLock {
                $0.open?.cancel()
                $0.readiness?.cancel()
            }
            self.cancelStartIfMatching(gen: targetGen, request: request)
        }

        timerHandles.withLock {
            $0.open?.cancel()
            $0.readiness?.cancel()
            $0.open = nil
            $0.readiness = nil
        }
        return report
    }

    /// Stops microphone capture asynchronously off the main thread and discards buffered tail PCM.
    /// When `sessionToken` is provided, becomes a no-op if a newer session token owns the mic.
    func stop(sessionToken: UInt64? = nil) {
        guard let stopped = stopCaptureState(mode: .discard, sessionToken: sessionToken) else { return }
        let (stoppedGen, session, req) = stopped
        fence.deactivate(captureGen: stoppedGen)
        session?.deactivate()
        if let req {
            let (won, resume) = req.cancel()
            if won { resume?() }
        }
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            session?.stopAndDispose()
            self.teardownLifecycleSession(matchingGen: stoppedGen)
            self.pcmQueue.sync {
                _ = self.pcmBufferState.drain(matchingGen: stoppedGen)
            }
        }
    }

    /// Stops microphone capture off the main thread and returns any trailing PCM bytes not yet emitted.
    func stopAndDrainTailAsync(sessionToken: UInt64? = nil) async -> Data {
        await stopAndDrainTailWithStatusAsync(sessionToken: sessionToken, timeoutSeconds: 1.5).data
    }

    /// Stops microphone capture off the main thread with a bounded teardown wait.
    /// Both normal and timeout paths contend on serial `pcmQueue` through one `CaptureDrainClaim`
    /// so a timeout can never steal or lose a valid tail already drained by the normal path.
    /// When `sessionToken` is provided, becomes a no-op if a newer session token owns the mic.
    func stopAndDrainTailWithStatusAsync(
        sessionToken: UInt64? = nil,
        timeoutSeconds: Double = 1.5
    ) async -> (data: Data, timedOut: Bool) {
        guard let stopped = stopCaptureState(mode: .drain, sessionToken: sessionToken) else {
            return (data: Data(), timedOut: false)
        }
        let (stoppedGen, session, req) = stopped
        fence.deactivate(captureGen: stoppedGen)
        session?.deactivate()
        if let req {
            let (won, resume) = req.cancel()
            if won { resume?() }
        }

        return await withCheckedContinuation { (continuation: CheckedContinuation<(data: Data, timedOut: Bool), Never>) in
            let claim = CaptureDrainClaim()

            let timeoutTask = Task.detached(priority: .userInitiated) { [weak self] in
                let clamped = min(max(timeoutSeconds, 0.0), 30.0)
                try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                guard !Task.isCancelled, let self, !claim.isClaimed else { return }
                self.pcmQueue.async { [weak self] in
                    guard let self else {
                        guard claim.claimAndRun({ () }) != nil else { return }
                        DispatchQueue.global(qos: .userInitiated).async {
                            continuation.resume(returning: (data: Data(), timedOut: true))
                        }
                        return
                    }
                    guard let tail = claim.claimAndRun({
                        self.pcmBufferState.drain(matchingGen: stoppedGen)?.tail ?? Data()
                    }) else { return }
                    // Resume strictly outside `pcmQueue` and all locks.
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(returning: (data: tail, timedOut: true))
                    }
                }
            }

            lifecycleQueue.async { [weak self] in
                guard let self else {
                    timeoutTask.cancel()
                    guard claim.claimAndRun({ () }) != nil else { return }
                    continuation.resume(returning: (data: Data(), timedOut: false))
                    return
                }
                session?.stopAndDispose()
                self.teardownLifecycleSession(matchingGen: stoppedGen)
                let drained = self.pcmQueue.sync {
                    claim.claimAndRun {
                        self.pcmBufferState.drain(matchingGen: stoppedGen)?.tail ?? Data()
                    }
                }
                timeoutTask.cancel()
                guard let tail = drained else { return }
                // Resume strictly outside `pcmQueue` and all locks.
                continuation.resume(returning: (data: tail, timedOut: false))
            }
        }
    }

    /// Stops microphone capture off the main thread and flushes any trailing PCM bytes directly
    /// through `onPCMChunk(tail, token)` on `pcmQueue` in strict FIFO order (no MainActor hop).
    func stopAndFlushTailToCallbackAsync(sessionToken: UInt64? = nil) async {
        _ = await stopAndFlushTailToCallbackWithStatusAsync(sessionToken: sessionToken, timeoutSeconds: 1.5)
    }

    /// Stops microphone capture off the main thread and flushes any trailing PCM bytes through
    /// `onPCMChunk(tail, token)` on `pcmQueue`. Joins any concurrent flush for the same stopped
    /// generation (e.g. pause followed immediately by stop) and returns `false` if teardown timed out.
    /// When `sessionToken` is provided, becomes a no-op returning `true` if a newer token owns the mic.
    @discardableResult
    func stopAndFlushTailToCallbackWithStatusAsync(
        sessionToken: UInt64? = nil,
        timeoutSeconds: Double = 1.5
    ) async -> Bool {
        enum FlushAction {
            case noop
            case join(Task<Bool, Never>)
            case start(gen: UInt64, task: Task<Bool, Never>)
        }

        let action: FlushAction = stateLock.withLock { state in
            if state.activeSession == nil, state.activeRequest == nil, let existing = state.inFlightFlush {
                if sessionToken == nil || existing.sessionToken == sessionToken {
                    return .join(existing.task)
                }
                return .noop
            }
            if let expectedToken = sessionToken, state.activeSessionToken != expectedToken {
                return .noop
            }
            let stoppedGen = state.captureGen
            let tokenToRecord = state.activeSessionToken
            state.captureGen &+= 1
            let session = state.activeSession
            let req = state.activeRequest
            state.activeSessionToken = nil
            state.activeSession = nil
            state.activeRequest = nil
            state.stopMode = .flush

            let flushTask = Task.detached(priority: .userInitiated) { [self] () -> Bool in
                // Both callers must wait for the last admitted enqueue before either drain can run.
                // The worker waits for the fence without holding stateLock.
                fence.deactivate(captureGen: stoppedGen)
                session?.deactivate()
                if let req {
                    let (won, resume) = req.cancel()
                    if won { resume?() }
                }
                return await self.performFlush(
                    stoppedGen: stoppedGen,
                    session: session,
                    timeoutSeconds: timeoutSeconds
                )
            }
            state.inFlightFlush = (gen: stoppedGen, sessionToken: tokenToRecord, task: flushTask)
            return .start(gen: stoppedGen, task: flushTask)
        }

        switch action {
        case .noop:
            return true
        case .join(let existingTask):
            #if CAPTURE_RACE_CHECKS
            flushJoined.signal()
            #endif
            return await existingTask.value
        case .start(let stoppedGen, let flushTask):
            let ok = await flushTask.value
            stateLock.withLock { state in
                if state.inFlightFlush?.gen == stoppedGen {
                    state.inFlightFlush = nil
                }
            }
            return ok
        }
    }

    private func performFlush(
        stoppedGen: UInt64,
        session: CaptureSession?,
        timeoutSeconds: Double
    ) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let claim = CaptureDrainClaim()

            let timeoutTask = Task.detached(priority: .userInitiated) { [weak self] in
                let clamped = min(max(timeoutSeconds, 0.0), 30.0)
                try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                guard !Task.isCancelled, let self, !claim.isClaimed else { return }
                self.pcmQueue.async { [weak self] in
                    guard let self else {
                        guard claim.claimAndRun({ () }) != nil else { return }
                        DispatchQueue.global(qos: .userInitiated).async {
                            continuation.resume(returning: false)
                        }
                        return
                    }
                    let won = claim.claimAndRun { () -> Bool in
                        if let drained = self.pcmBufferState.drain(matchingGen: stoppedGen),
                           !drained.tail.isEmpty, drained.token != 0
                        {
                            self.onPCMChunk?(drained.tail, drained.token)
                        }
                        return true
                    } != nil
                    guard won else { return }
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(returning: false)
                    }
                }
            }

            lifecycleQueue.async { [weak self] in
                guard let self else {
                    timeoutTask.cancel()
                    guard claim.claimAndRun({ () }) != nil else { return }
                    continuation.resume(returning: false)
                    return
                }
                session?.stopAndDispose()
                self.teardownLifecycleSession(matchingGen: stoppedGen)
                let won = self.pcmQueue.sync {
                    claim.claimAndRun { () -> Bool in
                        if let drained = self.pcmBufferState.drain(matchingGen: stoppedGen),
                           !drained.tail.isEmpty, drained.token != 0
                        {
                            self.onPCMChunk?(drained.tail, drained.token)
                        }
                        return true
                    } != nil
                }
                timeoutTask.cancel()
                guard won else { return }
                continuation.resume(returning: true)
            }
        }
    }

    // MARK: - Lifecycle Helpers

    #if CAPTURE_RACE_CHECKS
    // Hardware-free checks still use the real reservation, stop, admission and drain paths.
    let flushJoined = DispatchSemaphore(value: 0)
    var testLifecycleQueue: DispatchQueue { lifecycleQueue }
    var reservedToken: UInt64? { stateLock.withLock { $0.activeSessionToken } }
    var hasLiveInput: Bool { lifecycleQueue.sync { lifecycleSession != nil } }

    func admitTestBuffer(_ data: Data, beforeEnqueue: () -> Void) -> Bool {
        let (gen, token) = stateLock.withLock { ($0.captureGen, $0.activeSessionToken) }
        guard let token else { return false }
        return fence.admitAndEnqueue(captureGen: gen, onEnqueue: {
            beforeEnqueue()
            pcmQueue.async {
                _ = self.pcmBufferState.append(data: data, captureGen: gen, sessionToken: token)
            }
        }, onAccepted: {})
    }
    #endif

    private func isGenerationCurrent(_ gen: UInt64) -> Bool {
        stateLock.withLock { $0.captureGen == gen }
    }

    private func stopCaptureState(
        mode: CaptureStopMode,
        sessionToken: UInt64?
    ) -> (UInt64, CaptureSession?, AudioStartRequest?)? {
        stateLock.withLock { state in
            if let expectedToken = sessionToken {
                guard state.activeSessionToken == expectedToken else {
                    return nil
                }
            }
            let stoppedGen = state.captureGen
            state.captureGen &+= 1
            let session = state.activeSession
            let req = state.activeRequest
            state.activeSessionToken = nil
            state.activeSession = nil
            state.activeRequest = nil
            state.stopMode = mode
            return (stoppedGen, session, req)
        }
    }

    private func stopGeneration(_ targetGen: UInt64, mode: CaptureStopMode) {
        let session: CaptureSession? = stateLock.withLock { state in
            guard state.captureGen == targetGen else { return nil }
            state.captureGen &+= 1
            let sess = state.activeSession
            state.activeSessionToken = nil
            state.activeSession = nil
            state.activeRequest = nil
            state.stopMode = mode
            return sess
        }
        fence.deactivate(captureGen: targetGen)
        session?.deactivate()
        guard session != nil else { return }
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            session?.stopAndDispose()
            self.teardownLifecycleSession(matchingGen: targetGen)
            if mode == .discard {
                self.pcmQueue.sync {
                    _ = self.pcmBufferState.drain(matchingGen: targetGen)
                }
            }
        }
    }

    private func teardownAfterRequestWon(gen targetGen: UInt64, request: AudioStartRequest, mode: CaptureStopMode) {
        let session: CaptureSession? = stateLock.withLock { state in
            guard state.captureGen == targetGen else { return nil }
            state.captureGen &+= 1
            let sess = state.activeSession
            state.activeSessionToken = nil
            state.activeSession = nil
            if state.activeRequest === request {
                state.activeRequest = nil
            }
            state.stopMode = mode
            return sess
        }
        fence.deactivate(captureGen: targetGen)
        session?.deactivate()
        if let session {
            lifecycleQueue.async { [weak self] in
                session.stopAndDispose()
                self?.teardownLifecycleSession(matchingGen: targetGen)
                if mode == .discard {
                    self?.pcmQueue.sync {
                        _ = self?.pcmBufferState.drain(matchingGen: targetGen)
                    }
                }
            }
        }
    }

    private func cancelStartIfMatching(gen targetGen: UInt64, request: AudioStartRequest) {
        let (won, resume) = request.cancel()
        guard won else { return }
        teardownAfterRequestWon(gen: targetGen, request: request, mode: .discard)
        resume?()
    }

    private func failStartIfMatching(gen targetGen: UInt64, request: AudioStartRequest, error: Error) {
        let (won, resume) = request.fail(error: error)
        guard won else { return }
        teardownAfterRequestWon(gen: targetGen, request: request, mode: .discard)
        resume?()
    }

    private func discardPCMIfStopModeDiscard(matchingGen targetGen: UInt64) {
        let shouldDiscard = stateLock.withLock { state -> Bool in
            // Only discard when this exact generation was stopped with `.discard` or `.none`.
            // If superseded by `.drain`/`.flush` or by a newer `startAsync`, leave pending PCM untouched.
            guard state.captureGen == targetGen &+ 1 else { return false }
            return state.stopMode == .discard || state.stopMode == .none
        }
        guard shouldDiscard else { return }
        pcmQueue.sync {
            _ = self.pcmBufferState.drain(matchingGen: targetGen)
        }
    }

    private func startWithRetryOnLifecycleQueue(
        targetGen: UInt64,
        sessionToken: UInt64,
        request: AudioStartRequest,
        onQueueStarted: (@Sendable () -> Void)?
    ) throws -> UInt64 {
        do {
            return try startWithLiveInputDeviceOnLifecycleQueue(
                targetGen: targetGen,
                sessionToken: sessionToken,
                request: request,
                onQueueStarted: onQueueStarted
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // CoreAudio can transiently fail right after sleep/wake or Bluetooth route switches.
            teardownLifecycleSession(matchingGen: targetGen)
            guard CFAbsoluteTimeGetCurrent() < request.openDeadline else {
                throw error
            }
            Thread.sleep(forTimeInterval: 0.12)
            guard isGenerationCurrent(targetGen), !request.isSettled else {
                throw CancellationError()
            }
            return try startWithLiveInputDeviceOnLifecycleQueue(
                targetGen: targetGen,
                sessionToken: sessionToken,
                request: request,
                onQueueStarted: onQueueStarted
            )
        }
    }

    private func startWithLiveInputDeviceOnLifecycleQueue(
        targetGen: UInt64,
        sessionToken: UInt64,
        request: AudioStartRequest,
        onQueueStarted: (@Sendable () -> Void)?
    ) throws -> UInt64 {
        #if CAPTURE_RACE_CHECKS
        dispatchPrecondition(condition: .onQueue(lifecycleQueue))
        guard let id = request.nextAttempt(deviceName: "Test input", transportType: "virtual") else {
            throw CancellationError()
        }
        let session = CaptureSession { _, _, _, _, _ in }
        try stateLock.withLock { state in
            guard state.captureGen == targetGen else { throw CancellationError() }
            state.activeSession = session
        }
        lifecycleSession = (targetGen, session)
        pcmQueue.sync { pcmBufferState.resetForCapture(captureGen: targetGen, sessionToken: sessionToken) }
        fence.activate(captureGen: targetGen)
        let now = CFAbsoluteTimeGetCurrent()
        request.markQueueStarted(attemptID: id, at: now)?()
        onQueueStarted?()
        request.observeBuffer(attemptID: id, sampleCount: 1, firstNonZeroSampleIndex: 0, at: now)?()
        return id
        #else
        guard let deviceID = resolveLiveInputDeviceID() else {
            throw NSError(
                domain: "MurmAudio",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone found (check Sound Input settings and macOS Mic permission)."]
            )
        }

        pcmQueue.sync {
            self.pcmBufferState.resetForCapture(captureGen: targetGen, sessionToken: sessionToken)
        }

        let targetUID = deviceUID(of: deviceID)
        let primaryName = deviceName(of: deviceID)
        let primaryTransport = transportTypeString(of: deviceID)
        do {
            return try startAudioQueue(
                deviceUID: targetUID,
                deviceName: primaryName,
                transportType: primaryTransport,
                targetGen: targetGen,
                sessionToken: sessionToken,
                request: request,
                onQueueStarted: onQueueStarted
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // If explicit UID binding failed (e.g. device changed mid-flight), fall back to system default input.
            if targetUID != nil {
                teardownLifecycleSession(matchingGen: targetGen)
                guard isGenerationCurrent(targetGen), !request.isSettled else {
                    throw CancellationError()
                }
                let fallbackID = defaultSystemInputDeviceID()
                let fallbackName = fallbackID.map { deviceName(of: $0) } ?? "System Default"
                let fallbackTransport = fallbackID.map { transportTypeString(of: $0) } ?? "unknown"
                return try startAudioQueue(
                    deviceUID: nil,
                    deviceName: fallbackName,
                    transportType: fallbackTransport,
                    targetGen: targetGen,
                    sessionToken: sessionToken,
                    request: request,
                    onQueueStarted: onQueueStarted
                )
            } else {
                throw error
            }
        }
        #endif
    }

    private func startAudioQueue(
        deviceUID: String?,
        deviceName: String,
        transportType: String,
        targetGen: UInt64,
        sessionToken: UInt64,
        request: AudioStartRequest,
        onQueueStarted: (@Sendable () -> Void)?
    ) throws -> UInt64 {
        guard let attemptID = request.nextAttempt(deviceName: deviceName, transportType: transportType) else {
            throw CancellationError()
        }

        var format = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        let session = CaptureSession { [weak self] data, level, sampleCount, firstNonZeroIndex, observedAt in
            guard let self else { return }
            var resumeAfterLock: (() -> Void)?
            _ = self.fence.admitAndEnqueue(
                captureGen: targetGen,
                onEnqueue: {
                    self.pcmQueue.async { [weak self] in
                        guard let self else { return }
                        guard self.pcmBufferState.activeCaptureGen == targetGen,
                              self.pcmBufferState.activePCMToken == sessionToken else { return }
                        self.onAudioLevel?(level)
                        let chunks = self.pcmBufferState.append(
                            data: data,
                            captureGen: targetGen,
                            sessionToken: sessionToken
                        )
                        for chunk in chunks {
                            self.onPCMChunk?(chunk, sessionToken)
                        }
                    }
                },
                onAccepted: {
                    resumeAfterLock = request.observeBuffer(
                        attemptID: attemptID,
                        sampleCount: sampleCount,
                        firstNonZeroSampleIndex: firstNonZeroIndex,
                        at: observedAt
                    )
                }
            )
            resumeAfterLock?()
        }

        let retainedUserData = Unmanaged.passRetained(session).toOpaque()
        var queueRef: AudioQueueRef?
        let createStatus = AudioQueueNewInput(
            &format,
            audioQueueInputCallback,
            retainedUserData,
            nil,
            nil,
            0,
            &queueRef
        )
        guard createStatus == noErr, let aq = queueRef else {
            Unmanaged<CaptureSession>.fromOpaque(retainedUserData).release()
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(createStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize microphone AudioQueue (status \(createStatus))."]
            )
        }

        session.attach(queue: aq, retainedRef: retainedUserData)
        self.lifecycleSession = (gen: targetGen, session: session)
        let registered = stateLock.withLock { state -> Bool in
            guard state.captureGen == targetGen else { return false }
            state.activeSession = session
            return true
        }
        guard registered else {
            teardownLifecycleSession(matchingGen: targetGen)
            discardPCMIfStopModeDiscard(matchingGen: targetGen)
            throw CancellationError()
        }

        if let uid = deviceUID {
            let cfStr = uid as CFString
            var unmanagedUID = Unmanaged.passUnretained(cfStr)
            let bindStatus = withExtendedLifetime(cfStr) {
                AudioQueueSetProperty(
                    aq,
                    kAudioQueueProperty_CurrentDevice,
                    &unmanagedUID,
                    UInt32(MemoryLayout<Unmanaged<CFString>>.size)
                )
            }
            if bindStatus != noErr {
                teardownLifecycleSession(matchingGen: targetGen)
                throw NSError(
                    domain: NSOSStatusErrorDomain,
                    code: Int(bindStatus),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to bind microphone device (status \(bindStatus))."]
                )
            }
        }

        for _ in 0..<bufferCount {
            var bufferRef: AudioQueueBufferRef?
            let allocStatus = AudioQueueAllocateBuffer(aq, bufferByteSize, &bufferRef)
            guard allocStatus == noErr, let buf = bufferRef else {
                teardownLifecycleSession(matchingGen: targetGen)
                throw NSError(
                    domain: NSOSStatusErrorDomain,
                    code: Int(allocStatus),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to allocate microphone buffer (status \(allocStatus))."]
                )
            }
            let enqueueStatus = AudioQueueEnqueueBuffer(aq, buf, 0, nil)
            guard enqueueStatus == noErr else {
                teardownLifecycleSession(matchingGen: targetGen)
                throw NSError(
                    domain: NSOSStatusErrorDomain,
                    code: Int(enqueueStatus),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to enqueue microphone buffer (status \(enqueueStatus))."]
                )
            }
        }

        guard isGenerationCurrent(targetGen), !request.isSettled else {
            teardownLifecycleSession(matchingGen: targetGen)
            discardPCMIfStopModeDiscard(matchingGen: targetGen)
            throw CancellationError()
        }

        // Activate admission fence immediately before AudioQueueStart so early callbacks are latched.
        fence.activate(captureGen: targetGen)

        let startStatus = AudioQueueStart(aq, nil)
        guard startStatus == noErr else {
            fence.deactivate(captureGen: targetGen)
            teardownLifecycleSession(matchingGen: targetGen)
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(startStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to start microphone capture (status \(startStatus))."]
            )
        }

        // Re-check supersession after AudioQueueStart returns. If stopped with `.drain`/`.flush`,
        // preserve any PCM already enqueued instead of discarding it.
        guard isGenerationCurrent(targetGen), !request.isSettled else {
            fence.deactivate(captureGen: targetGen)
            teardownLifecycleSession(matchingGen: targetGen)
            discardPCMIfStopModeDiscard(matchingGen: targetGen)
            throw CancellationError()
        }

        let queueStartedAt = CFAbsoluteTimeGetCurrent()
        let resumeAfterStart = request.markQueueStarted(attemptID: attemptID, at: queueStartedAt)
        resumeAfterStart?()
        onQueueStarted?()
        return attemptID
    }

    private func teardownLifecycleSession(matchingGen: UInt64) {
        guard let entry = lifecycleSession, entry.gen == matchingGen else { return }
        lifecycleSession = nil
        stateLock.withLock { state in
            if state.activeSession === entry.session {
                state.activeSession = nil
            }
        }
        entry.session.stopAndDispose()
    }

    /// Tears down a predecessor session ONLY if it is strictly older than `targetGen`.
    private func teardownPredecessorLifecycleSession(olderThan targetGen: UInt64) {
        guard let entry = lifecycleSession, entry.gen < targetGen else { return }
        lifecycleSession = nil
        stateLock.withLock { state in
            if state.activeSession === entry.session {
                state.activeSession = nil
            }
        }
        entry.session.stopAndDispose()
    }

    // MARK: - CoreAudio Input Device Resolution

    /// Resolves a currently alive CoreAudio input device, preferring the system default input
    /// and falling back to an alive built-in (or any alive) input device if the default is stale.
    private func resolveLiveInputDeviceID() -> AudioDeviceID? {
        if let defaultID = defaultSystemInputDeviceID(), isUsableInputDevice(defaultID) {
            return defaultID
        }

        let candidates = allAudioDeviceIDs().filter { isUsableInputDevice($0) }
        if let builtIn = candidates.first(where: { transportType(of: $0) == kAudioDeviceTransportTypeBuiltIn }) {
            return builtIn
        }
        return candidates.first
    }

    private func defaultSystemInputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private func allAudioDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var propSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &propSize
        ) == noErr, propSize > 0 else {
            return []
        }

        let count = Int(propSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &propSize,
            &devices
        ) == noErr else {
            return []
        }
        return devices
    }

    private func isUsableInputDevice(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }

        var isAlive: UInt32 = 0
        var aliveSize = UInt32(MemoryLayout<UInt32>.size)
        var aliveAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let aliveStatus = AudioObjectGetPropertyData(
            deviceID,
            &aliveAddress,
            0,
            nil,
            &aliveSize,
            &isAlive
        )
        guard aliveStatus == noErr, isAlive != 0 else { return false }

        return inputChannelCount(of: deviceID) > 0
    }

    private func inputChannelCount(of deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var propSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &propSize) == noErr,
              propSize >= MemoryLayout<AudioBufferList>.size else {
            return 0
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(propSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &propSize, rawPtr) == noErr else {
            return 0
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(
            rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        )
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func transportType(of deviceID: AudioDeviceID) -> UInt32 {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else {
            return 0
        }
        return transport
    }

    private func transportTypeString(of deviceID: AudioDeviceID) -> String {
        switch transportType(of: deviceID) {
        case kAudioDeviceTransportTypeBuiltIn:
            return "built-in"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return "bluetooth"
        case kAudioDeviceTransportTypeUSB:
            return "usb"
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate:
            return "virtual"
        default:
            return "unknown"
        }
    }

    private func deviceName(of deviceID: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &name
        )
        guard status == noErr, let cfStr = name?.takeRetainedValue() else {
            return ""
        }
        return cfStr as String
    }

    private func deviceUID(of deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &uid
        )
        guard status == noErr, let cfStr = uid?.takeRetainedValue() else {
            return nil
        }
        return cfStr as String
    }
}

// MARK: - AudioQueue Session & C Callback

/// Owns one `AudioQueueRef` instance with lock-free-safe stop/dispose semantics.
/// Retained via `Unmanaged` until `AudioQueueDispose(aq, true)` completes so callbacks
/// can never dereference a deallocated object.
private final class CaptureSession: @unchecked Sendable {
    private let activeLock = OSAllocatedUnfairLock(initialState: true)
    private let disposeLock = OSAllocatedUnfairLock(initialState: false)
    private let onBuffer: (Data, Float, Int, Int?, Double) -> Void
    private var queue: AudioQueueRef?
    private var retainedRef: UnsafeMutableRawPointer?

    init(onBuffer: @escaping (Data, Float, Int, Int?, Double) -> Void) {
        self.onBuffer = onBuffer
    }

    func attach(queue: AudioQueueRef, retainedRef: UnsafeMutableRawPointer) {
        self.queue = queue
        self.retainedRef = retainedRef
    }

    var isActive: Bool {
        activeLock.withLock { $0 }
    }

    func deactivate() {
        activeLock.withLock { $0 = false }
    }

    func handleBuffer(queue inAQ: AudioQueueRef, buffer inBuffer: AudioQueueBufferRef) {
        guard isActive else { return }

        let byteCount = Int(inBuffer.pointee.mAudioDataByteSize)
        if byteCount >= MemoryLayout<Int16>.size {
            let sampleCount = byteCount / MemoryLayout<Int16>.size
            let int16Ptr = inBuffer.pointee.mAudioData.assumingMemoryBound(to: Int16.self)
            var sumSq: Float = 0
            var firstNonZeroIndex: Int? = nil
            for i in 0..<sampleCount {
                let raw = int16Ptr[i]
                if firstNonZeroIndex == nil && raw != 0 {
                    firstNonZeroIndex = i
                }
                let s = Float(raw) / 32768.0
                sumSq += s * s
            }
            let rms = sqrt(sumSq / Float(max(sampleCount, 1)))
            let level = min(1.0, max(0.0, rms * 6.0))
            let data = Data(bytes: inBuffer.pointee.mAudioData, count: byteCount)
            let observedAt = CFAbsoluteTimeGetCurrent()
            onBuffer(data, level, sampleCount, firstNonZeroIndex, observedAt)
        }

        if isActive {
            _ = AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, nil)
        }
    }

    func stopAndDispose() {
        activeLock.withLock { $0 = false }
        let shouldDispose = disposeLock.withLock { already -> Bool in
            if already { return false }
            already = true
            return true
        }
        guard shouldDispose else { return }
        if let aq = queue {
            queue = nil
            AudioQueueStop(aq, true)
            AudioQueueDispose(aq, true)
        }
        if let ref = retainedRef {
            retainedRef = nil
            Unmanaged<CaptureSession>.fromOpaque(ref).release()
        }
    }
}

private func audioQueueInputCallback(
    inUserData: UnsafeMutableRawPointer?,
    inAQ: AudioQueueRef,
    inBuffer: AudioQueueBufferRef,
    inStartTime: UnsafePointer<AudioTimeStamp>,
    inNumberPacketDescriptions: UInt32,
    inPacketDescs: UnsafePointer<AudioStreamPacketDescription>?
) {
    guard let inUserData else { return }
    let session = Unmanaged<CaptureSession>.fromOpaque(inUserData).takeUnretainedValue()
    session.handleBuffer(queue: inAQ, buffer: inBuffer)
}
