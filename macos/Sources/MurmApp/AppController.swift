import AppKit
import Combine
import Foundation
import os
import SwiftUI

/// Central @MainActor coordinator tying global hotkeys, audio capture, native ASR/LLM runtime,
/// floating HUD, and pasteboard-safe text injection together.
@MainActor
final class AppController: ObservableObject {
    // User settings
    @Published var mode: DictationMode = .raw {
        didSet {
            guard !isLoadingSettings else { return }
            UserDefaults.standard.set(mode.rawValue, forKey: "murm.mode")
        }
    }
    @Published var llmModelChoice: LLMModelOption = .gemma4E4B {
        didSet {
            guard !isLoadingSettings else { return }
            let choice = llmModelChoice
            Task { await self.applyLLMModelChoice(choice) }
        }
    }
    @Published var styleChoice: StyleOption = .auto {
        didSet {
            guard !isLoadingSettings else { return }
            UserDefaults.standard.set(styleChoice.rawValue, forKey: "murm.style")
        }
    }
    @Published var hotkeyChoice: HotkeyChoice = .optionSpace {
        didSet {
            guard !isLoadingSettings else { return }
            UserDefaults.standard.set(hotkeyChoice.rawValue, forKey: "murm.hotkey")
            hotkeyManager.hotkey = hotkeyChoice
            hotkeyActive = hotkeyManager.start()
        }
    }
    @Published var clausePipelineEnabled: Bool = true {
        didSet {
            guard !isLoadingSettings else { return }
            UserDefaults.standard.set(clausePipelineEnabled, forKey: "murm.pipeline")
        }
    }
    @Published var soundCueEnabled: Bool = true {
        didSet {
            guard !isLoadingSettings else { return }
            UserDefaults.standard.set(soundCueEnabled, forKey: "murm.soundCue")
        }
    }
    @Published var preferClipboardMode: Bool = false {
        didSet {
            guard !isLoadingSettings else { return }
            UserDefaults.standard.set(preferClipboardMode, forKey: "murm.preferClipboardMode")
        }
    }
    @Published var longSilenceTimeout: LongSilenceTimeoutOption = .oneMinute {
        didSet {
            guard !isLoadingSettings else { return }
            UserDefaults.standard.set(longSilenceTimeout.rawValue, forKey: "murm.longSilenceTimeoutSeconds")
            let seconds = longSilenceTimeout.seconds
            if let live = activeLongSession {
                Task { await live.updateSilenceAutoStopSeconds(seconds) }
            }
        }
    }

    // Live UI & status state
    @Published var hudPhase: HUDPhase = .hidden
    @Published var hudBannerNotice: (text: String, isError: Bool)?
    @Published private(set) var isRecording = false
    @Published private(set) var isFinalizing = false
    @Published var livePreview: String = ""
    @Published var audioLevel: Float = 0.0
    @Published var pipelinedClauses: Int = 0
    @Published var isStartingDaemon: Bool = false
    @Published var warmupStatusText: String?
    @Published var daemonStatus: DaemonStatusResponse?
    @Published var recentHistory: [HistoryItem] = []
    @Published var dictionaryTerms: [DictionaryEntry] = []
    @Published var snippetsList: [SnippetEntry] = []
    @Published var longSessions: [LongRecordingRecord] = []
    @Published var activeLongSessionRecord: LongRecordingRecord?
    @Published var activeLongPartialText: String = ""
    @Published var activeLongElapsedS: Double = 0
    @Published var activeLongSilenceCountdownS: Int?
    @Published var isLongRecording: Bool = false
    @Published var isLongPaused: Bool = false
    @Published var isLongFinalizing: Bool = false
    @Published private(set) var isOpeningLongMic: Bool = false
    @Published var isTogglingLongPause: Bool = false
    @Published var longPostProcessStatusByID: [String: String] = [:]
    @Published private(set) var renamingLongSessionIDs: Set<String> = []
    @Published var selectedLongSessionID: String?
    @Published var hasMicPermission: Bool = false
    @Published var hasAccessibilityPermission: Bool = false
    @Published var hotkeyActive: Bool = false
    @Published var lastError: String?

    let updater = UpdateManager()
    var onRequestClosePopover: (() -> Void)?

    private let engine = NativeEngine()
    private let audio = AudioCapture()
    private let hotkeyManager = HotkeyManager()
    private lazy var hud = FloatingHUDWindowController(controller: self)
    private lazy var dictionaryWindow = DictionaryWindowController(controller: self)
    private lazy var longRecordingsWindow = LongRecordingsWindowController(controller: self)

    // Tracks a single dictation attempt from press through drain, commit, or cancellation.
    // Retained in `activeDictationAttempt` during drain and factory await so Tap 2 / Esc can cancel cleanly.
    private final class DictationAttempt {
        let sessionID: UInt64
        let sinkID: UInt64
        let audioOwnerID: UInt64
        let pressContext: HotkeyPressContext
        let isCommand: Bool
        let initialMode: String
        let resolvedStyle: String
        let usePipeline: Bool
        let fallbackMode: String?
        let defaultContextSummary: String
        let pcmStream: AsyncStream<Data>
        let contextBox: DeferredContextBox
        let metricsBox: AudioStartupMetricsBox
        let coldLLMGate: ColdLLMGate?
        let micOpenStartedAt: Double

        var hudShownAt: Double?
        var didShowHUD: Bool = false
        var effectiveHUDIsCommand: Bool
        var lifecycleAllowsPresentation: Bool = true
        var isClaimed: Bool = false
        var isCancelledOrAborted: Bool = false
        var isCommitted: Bool = false
        var consumedPCMStream: Bool = false
        var sessionStartTask: Task<NativeDictationSession, Error>?
        var activeSession: NativeDictationSession?
        var activeCommitTask: Task<DictationResult, Error>?

        init(
            sessionID: UInt64,
            sinkID: UInt64,
            audioOwnerID: UInt64,
            pressContext: HotkeyPressContext,
            isCommand: Bool,
            initialMode: String,
            resolvedStyle: String,
            usePipeline: Bool,
            fallbackMode: String?,
            defaultContextSummary: String,
            pcmStream: AsyncStream<Data>,
            contextBox: DeferredContextBox,
            metricsBox: AudioStartupMetricsBox,
            coldLLMGate: ColdLLMGate?,
            micOpenStartedAt: Double
        ) {
            self.sessionID = sessionID
            self.sinkID = sinkID
            self.audioOwnerID = audioOwnerID
            self.pressContext = pressContext
            self.isCommand = isCommand
            self.initialMode = initialMode
            self.resolvedStyle = resolvedStyle
            self.usePipeline = usePipeline
            self.fallbackMode = fallbackMode
            self.defaultContextSummary = defaultContextSummary
            self.pcmStream = pcmStream
            self.contextBox = contextBox
            self.metricsBox = metricsBox
            self.coldLLMGate = coldLLMGate
            self.micOpenStartedAt = micOpenStartedAt
            self.effectiveHUDIsCommand = isCommand
        }
    }

    // Synchronous FIFO sink written directly from AudioCapture's serial pcmQueue (no MainActor hop,
    // no actor reentrancy reordering). Monotonic `id` ensures a stale cancelled session (e.g. Tap 1
    // of a double-tap) can never close a newer session's stream. Tracks exact accepted byte count.
    private let pcmSinkLock = OSAllocatedUnfairLock<(id: UInt64, cont: AsyncStream<Data>.Continuation?, bytes: Int)>(
        initialState: (0, nil, 0)
    )

    private var lifecycleCoordinator = DictationLifecycleCoordinator()
    private var activeDictationAttempt: DictationAttempt?
    private var activeLongSession: LongRecordingSession?
    private var longSessionStartTask: Task<LongRecordingSession, Error>?
    private var longListState = LongSessionListState()
    private var longSessionGenID: UInt64 { longListState.liveGenID }
    private var activeLongSinkID: UInt64?
    private var pendingLongPCMStream: AsyncStream<Data>?
    private var pendingLongGenID: UInt64?
    private var pendingLongStopClaimed: Bool = false
    private var isStartingLongRecording: Bool = false
    private var isLoadingSettings = false
    private var dictationSessionID: UInt64 { lifecycleCoordinator.activeSessionID }
    private var hideToastTask: Task<Void, Never>?
    private var hideBannerTask: Task<Void, Never>?
    private var pollTimer: Timer?

    // Scoped status slots so ASR and background LLM warmup never wipe each other's messages.
    private var manualWarmupStatusText: String?
    private var asrStatusText: String?
    private var llmStatusText: String?

    var isDictating: Bool {
        isRecording || isFinalizing || isLongRecording || isLongFinalizing
    }

    var isBusyWithLLMPostProcess: Bool {
        !longPostProcessStatusByID.isEmpty
    }

    var usesCustomLLMConfig: Bool {
        let cfg = engine.initialConfig
        return cfg.usesRemoteLLMAPI || LLMModelOption.matching(file: cfg.llmGGUFFile) == nil
    }

    var customLLMDisplayName: String {
        let cfg = engine.initialConfig
        return cfg.usesRemoteLLMAPI ? "API · \(cfg.effectiveLLMDisplayModel)" : cfg.effectiveLLMDisplayModel
    }

    var menuBarIcon: String {
        switch hudPhase {
        case .recording: return "waveform.circle.fill"
        case .longRecording(let isPaused): return isPaused ? "pause.circle.fill" : "record.circle.fill"
        case .finalizing, .longFinalizing: return "ellipsis.circle.fill"
        default: return "waveform"
        }
    }

    init() {
        loadSavedSettings()
        wireCallbacks()
        hotkeyManager.hotkey = hotkeyChoice
        refreshPermissions()
        startPolling()
        updater.startPeriodicChecks()
        Task {
            await refreshStatus()
            await refreshVocabulary()
            await refreshLongSessions()
        }
    }

    func shutdownForTermination() {
        finishPCMSink(trailingChunk: nil)
        audio.stop()
        activeLongSession?.flushWAVSync()
        engine.shutdownSync()
    }

    private func loadSavedSettings() {
        isLoadingSettings = true
        defer { isLoadingSettings = false }
        if let m = UserDefaults.standard.string(forKey: "murm.mode"), let val = DictationMode(rawValue: m) {
            mode = val
        } else {
            mode = DictationMode(rawValue: engine.initialConfig.defaultMode) ?? .raw
        }
        if let matched = LLMModelOption.matching(file: engine.initialConfig.llmGGUFFile) {
            llmModelChoice = matched
        }
        if let s = UserDefaults.standard.string(forKey: "murm.style"), let val = StyleOption(rawValue: s) {
            styleChoice = val
        }
        if UserDefaults.standard.object(forKey: "murm.preferClipboardMode") != nil {
            preferClipboardMode = UserDefaults.standard.bool(forKey: "murm.preferClipboardMode")
        }
        if let h = UserDefaults.standard.string(forKey: "murm.hotkey"), let val = HotkeyChoice(rawValue: h) {
            hotkeyChoice = val
        } else {
            // Default to Right Option (best experience with Accessibility); if user explicitly chose
            // Clipboard Mode, use zero-permission Option+Space.
            hotkeyChoice = preferClipboardMode ? .optionSpace : .rightOption
        }
        if UserDefaults.standard.object(forKey: "murm.pipeline") != nil {
            clausePipelineEnabled = UserDefaults.standard.bool(forKey: "murm.pipeline")
        }
        if UserDefaults.standard.object(forKey: "murm.soundCue") != nil {
            soundCueEnabled = UserDefaults.standard.bool(forKey: "murm.soundCue")
        }
        if UserDefaults.standard.object(forKey: "murm.longSilenceTimeoutSeconds") != nil {
            let secs = UserDefaults.standard.integer(forKey: "murm.longSilenceTimeoutSeconds")
            if let opt = LongSilenceTimeoutOption(rawValue: secs) {
                longSilenceTimeout = opt
            }
        }
    }

    private func wireCallbacks() {
        hotkeyManager.onPressStart = { [weak self] isCommand, pressContext in
            Task { @MainActor in
                await self?.beginDictation(isCommand: isCommand, pressContext: pressContext)
            }
        }
        hotkeyManager.onReleaseCommit = { [weak self] releasedAt in
            Task { @MainActor in
                await self?.commitDictation(releasedAt: releasedAt)
            }
        }
        hotkeyManager.onCancel = { [weak self] in
            Task { @MainActor in
                await self?.cancelDictation()
            }
        }
        hotkeyManager.onLongRecordStart = { [weak self] pressContext in
            Task { @MainActor in
                await self?.beginLongRecording(pressContext: pressContext)
            }
        }
        hotkeyManager.onLongRecordStop = { [weak self] in
            Task { @MainActor in
                await self?.stopLongRecording()
            }
        }

        audio.onAudioLevel = { [weak self] lvl in
            Task { @MainActor in
                self?.audioLevel = lvl
            }
        }
        // Yield directly from AudioCapture's serial pcmQueue into the FIFO AsyncStream so chunks
        // arrive in exact chronological order with zero MainActor scheduling overhead. Every chunk
        // carries its CaptureSession token so stale callbacks can never leak into a new session.
        audio.onPCMChunk = { [weak self] pcm, token in
            guard let self, !pcm.isEmpty else { return }
            self.pcmSinkLock.withLock { state in
                guard state.id == token, let cont = state.cont else { return }
                state.bytes += pcm.count
                _ = cont.yield(pcm)
            }
        }
    }

    private func claimAudioOwner() -> UInt64 {
        lifecycleCoordinator.activeAudioOwnerID &+= 1
        return lifecycleCoordinator.activeAudioOwnerID
    }

    private func stopAudioIfOwned(by ownerID: UInt64?, sessionToken: UInt64? = nil) {
        guard lifecycleCoordinator.ownsAudio(ownerID: ownerID) else { return }
        audio.stop(sessionToken: sessionToken)
    }

    private func installPCMSink() -> (stream: AsyncStream<Data>, sinkID: UInt64) {
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(6000))
        let (oldCont, newID) = pcmSinkLock.withLock { state -> (AsyncStream<Data>.Continuation?, UInt64) in
            let old = state.cont
            state.id &+= 1
            state.cont = continuation
            state.bytes = 0
            return (old, state.id)
        }
        oldCont?.finish()
        return (stream, newID)
    }

    @discardableResult
    private func finishPCMSink(sinkID: UInt64? = nil, trailingChunk: Data?) -> Int {
        let (cont, totalBytes) = pcmSinkLock.withLock { state -> (AsyncStream<Data>.Continuation?, Int) in
            if let sinkID, state.id != sinkID {
                return (nil, 0)
            }
            let current = state.cont
            state.cont = nil
            if current != nil, let trailingChunk, !trailingChunk.isEmpty {
                state.bytes += trailingChunk.count
            }
            return (current, state.bytes)
        }
        if let cont {
            if let trailingChunk, !trailingChunk.isEmpty {
                _ = cont.yield(trailingChunk)
            }
            cont.finish()
        }
        return totalBytes
    }

    private func clearHUDNotice() {
        hideBannerTask?.cancel()
        hideBannerTask = nil
        hudBannerNotice = nil
    }

    private func updateWarmupStatusText() {
        let next = manualWarmupStatusText ?? asrStatusText ?? llmStatusText
        if warmupStatusText != next {
            warmupStatusText = next
            if hudPhase != .hidden {
                hud.reposition()
            }
        }
    }

    private func clearDictationStatusText() {
        asrStatusText = nil
        llmStatusText = nil
        updateWarmupStatusText()
    }

    private func startPolling() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions()
                await self?.refreshStatus()
            }
        }
    }

    func refreshPermissions() {
        hasMicPermission = ContextAndPaste.microphoneAuthorized()
        let axNow = ContextAndPaste.accessibilityAuthorized(prompt: false)
        hasAccessibilityPermission = axNow
        if hotkeyChoice.requiresAccessibility && !axNow {
            if hotkeyManager.isRunning {
                hotkeyManager.stop()
            }
            hotkeyActive = false
        } else if (!hotkeyChoice.requiresAccessibility || axNow) && !hotkeyManager.isRunning {
            hotkeyActive = hotkeyManager.start()
        }
    }

    func requestMicrophonePermission() {
        ContextAndPaste.requestMicrophonePermission { [weak self] granted in
            self?.hasMicPermission = granted
            if !granted {
                ContextAndPaste.openPrivacySettings(pane: "Privacy_Microphone")
            }
        }
    }

    func requestAccessibilityPermission() {
        preferClipboardMode = false
        let granted = ContextAndPaste.accessibilityAuthorized(prompt: true)
        hasAccessibilityPermission = granted
        if granted {
            hotkeyActive = hotkeyManager.start()
        } else {
            ContextAndPaste.openPrivacySettings(pane: "Privacy_Accessibility")
        }
    }

    func switchToClipboardMode() {
        preferClipboardMode = true
        if hotkeyChoice.requiresAccessibility {
            hotkeyChoice = .optionSpace
        }
    }

    // MARK: - Native Runtime Control

    func refreshStatus() async {
        async let st = engine.status()
        async let hist = engine.recentHistoryAsync(limit: 8)
        daemonStatus = await st
        recentHistory = await hist
    }

    func startAndWarmDaemon() async {
        guard !isStartingDaemon, !isDictating else { return }
        isStartingDaemon = true
        manualWarmupStatusText = "Starting native runtime…"
        updateWarmupStatusText()
        lastError = nil
        defer {
            isStartingDaemon = false
            manualWarmupStatusText = nil
            updateWarmupStatusText()
        }

        do {
            let warmLLM = (mode == .clean)
            try await engine.warmup(asr: true, llm: warmLLM) { [weak self] msg in
                Task { @MainActor in
                    guard let self else { return }
                    self.manualWarmupStatusText = msg.isEmpty ? nil : msg
                    self.updateWarmupStatusText()
                }
            }
            await refreshStatus()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func unloadASR() async {
        guard !isDictating else { return }
        await engine.unload(target: "asr")
        await refreshStatus()
    }

    func unloadLLM() async {
        guard !isDictating, !isBusyWithLLMPostProcess else { return }
        await engine.unload(target: "llm")
        await refreshStatus()
    }

    private func applyLLMModelChoice(_ choice: LLMModelOption) async {
        guard !isDictating, !isBusyWithLLMPostProcess else { return }
        await engine.setLocalLLMModel(repo: choice.repo, file: choice.file)
        await refreshStatus()
    }

    // MARK: - Updates

    func checkForUpdates() async {
        await updater.checkForUpdates(userInitiated: true)
    }

    func installAvailableUpdate(_ release: AppReleaseInfo) async {
        await updater.upgrade(to: release) { [weak self] in
            await self?.engine.shutdown()
        }
    }

    // MARK: - Dictation Lifecycle

    func toggleManualDictation() async {
        guard !isLongRecording, !isLongFinalizing else { return }
        if isRecording {
            await commitDictation()
        } else if !isFinalizing {
            await beginDictation(isCommand: false)
        }
    }

    func beginDictation(isCommand: Bool, pressContext: HotkeyPressContext? = nil) async {
        guard !isRecording, !isFinalizing, !isLongRecording, !isLongFinalizing, !isStartingLongRecording else {
            pressContext?.coldLLMGate?.cancel()
            return
        }
        CrashDiagnostics.breadcrumb("beginDictation.start")
        hideToastTask?.cancel()
        hideToastTask = nil
        clearHUDNotice()
        if hudPhase != .hidden {
            hudPhase = .hidden
            hud.hide()
        }
        lastError = nil

        if !ContextAndPaste.microphoneAuthorized() {
            pressContext?.coldLLMGate?.cancel()
            hotkeyManager.resetSessionState()
            ContextAndPaste.requestMicrophonePermission { [weak self] granted in
                self?.hasMicPermission = granted
                if !granted {
                    self?.showErrorToast("Grant Microphone permission in System Settings")
                }
            }
            return
        }

        let micOpenStartedAt = CFAbsoluteTimeGetCurrent()
        let resolvedPressContext: HotkeyPressContext
        if let pressContext {
            resolvedPressContext = pressContext
        } else {
            let frontmost = NSWorkspace.shared.frontmostApplication
            resolvedPressContext = HotkeyPressContext(
                pressedAt: micOpenStartedAt,
                appPID: frontmost?.processIdentifier,
                bundleID: frontmost?.bundleIdentifier ?? "",
                appName: frontmost?.localizedName ?? "",
                pasteboardChangeCount: NSPasteboard.general.changeCount,
                origin: .manual,
                coldLLMGate: ColdLLMGate(pressAt: micOpenStartedAt, origin: .manual)
            )
        }

        let resolvedStyle = ContextAndPaste.resolveStyle(choice: styleChoice, bundleID: resolvedPressContext.bundleID)
        let initialMode = isCommand ? "command" : mode.rawValue
        let fallbackMode: String? = isCommand ? mode.rawValue : nil
        let usePipeline = clausePipelineEnabled && (initialMode == "clean" || fallbackMode == "clean")
        let trimmedAppName = resolvedPressContext.appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultContextSummary = trimmedAppName.isEmpty ? "" : "App: \(trimmedAppName)"

        // Deferred PID-bound AX + conditional clipboard fallback — zero synchronous AX IPC
        // and zero eager clipboard read on @MainActor.
        let appPID = resolvedPressContext.appPID
        let appName = resolvedPressContext.appName
        let expectedChangeCount = resolvedPressContext.pasteboardChangeCount
        let contextBox = DeferredContextBox(
            fallbackMode: fallbackMode ?? initialMode,
            defaultContextSummary: defaultContextSummary
        ) {
            let t0 = CFAbsoluteTimeGetCurrent()
            let summaryRes = ContextAndPaste.contextSummary(appName: appName, pid: appPID)
            var selectedText = ""
            var axTimedOut = summaryRes.timedOut
            var resolvedMode = initialMode

            if isCommand {
                if let pid = appPID {
                    switch ContextAndPaste.readSelectedTextViaAX(for: pid) {
                    case .text(let str):
                        selectedText = str
                    case .empty:
                        selectedText = ""
                    case .timedOut:
                        axTimedOut = true
                        selectedText = ""
                    case .unavailable:
                        selectedText = await ContextAndPaste.readClipboardIfUnchanged(
                            expectedChangeCount: expectedChangeCount
                        ) ?? ""
                    }
                } else {
                    selectedText = await ContextAndPaste.readClipboardIfUnchanged(
                        expectedChangeCount: expectedChangeCount
                    ) ?? ""
                }
                if selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    resolvedMode = fallbackMode ?? "clean"
                }
            }

            let elapsedMS = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            return DictationContextSnapshot(
                contextSummary: summaryRes.summary,
                selectedText: selectedText,
                effectiveMode: resolvedMode,
                axContextMS: elapsedMS,
                axTimedOut: axTimedOut
            )
        }
        contextBox.start()

        livePreview = ""
        pipelinedClauses = 0
        audioLevel = 0
        clearDictationStatusText()

        let (sessionID, _, audioOwnerID) = lifecycleCoordinator.beginDictation()
        let (pcmStream, sinkID) = installPCMSink()
        lifecycleCoordinator.activeDictationSinkID = sinkID
        lifecycleCoordinator.activeDictationAudioOwnerID = audioOwnerID

        let metricsBox = AudioStartupMetricsBox(openStartedAt: micOpenStartedAt, sampleRate: 16_000)
        let attempt = DictationAttempt(
            sessionID: sessionID,
            sinkID: sinkID,
            audioOwnerID: audioOwnerID,
            pressContext: resolvedPressContext,
            isCommand: isCommand,
            initialMode: initialMode,
            resolvedStyle: resolvedStyle,
            usePipeline: usePipeline,
            fallbackMode: fallbackMode,
            defaultContextSummary: defaultContextSummary,
            pcmStream: pcmStream,
            contextBox: contextBox,
            metricsBox: metricsBox,
            coldLLMGate: resolvedPressContext.coldLLMGate,
            micOpenStartedAt: micOpenStartedAt
        )
        activeDictationAttempt = attempt

        // Stay hidden until AudioCapture confirms readiness (zero premature recording HUD).
        isRecording = true

        do {
            _ = try await audio.startAsync(
                sessionToken: sinkID,
                readinessTimeoutSeconds: 0.25,
                metricsBox: metricsBox,
                onQueueStarted: { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        self.ensureDictationSessionStarted(for: attempt, triggeredByCommit: false)
                    }
                }
            )
        } catch is CancellationError {
            // If commitDictation() or cancelDictation() already claimed ownership, exit silently
            // without touching the sink, audio, or HUD.
            guard !attempt.isClaimed,
                  lifecycleCoordinator.activeSessionID == sessionID,
                  activeDictationAttempt === attempt,
                  self.isRecording
            else { return }
            await cancelAttemptStartState(attempt, errorMessage: nil)
            return
        } catch {
            guard !attempt.isClaimed,
                  lifecycleCoordinator.activeSessionID == sessionID,
                  activeDictationAttempt === attempt,
                  self.isRecording
            else { return }
            await cancelAttemptStartState(attempt, errorMessage: error.localizedDescription)
            return
        }

        // Recheck ownership and presentation permission after mic readiness resolves.
        guard !attempt.isClaimed,
              lifecycleCoordinator.activeSessionID == sessionID,
              activeDictationAttempt === attempt,
              self.isRecording,
              attempt.lifecycleAllowsPresentation
        else {
            return
        }

        lifecycleCoordinator.markRecording(sessionID: sessionID)
        ensureDictationSessionStarted(for: attempt, triggeredByCommit: false)

        // Non-blocking peek refines Command HUD mode only if AX already finished.
        let peeked = attempt.contextBox.peek()
        let hudIsCommand = peeked.map { $0.effectiveMode == "command" } ?? attempt.isCommand
        attempt.effectiveHUDIsCommand = hudIsCommand
        attempt.hudShownAt = CFAbsoluteTimeGetCurrent()
        attempt.didShowHUD = true
        hudPhase = .recording(isCommand: hudIsCommand, style: attempt.resolvedStyle)
        hud.show()

        // If Command mode context resolves after hud.show() and falls back to Clean/Raw,
        // update the active recording HUD so it reflects the effective mode cleanly.
        if attempt.isCommand && peeked == nil {
            let box = attempt.contextBox
            Task { @MainActor [weak self] in
                let snap = await box.resolve(timeoutSeconds: 0.5)
                guard let self,
                      !attempt.isCancelledOrAborted,
                      !attempt.isCommitted,
                      self.lifecycleCoordinator.activeSessionID == sessionID,
                      self.activeDictationAttempt === attempt,
                      self.isRecording,
                      attempt.lifecycleAllowsPresentation
                else { return }
                let effectiveIsCommand = (snap.effectiveMode == "command")
                if effectiveIsCommand != attempt.effectiveHUDIsCommand {
                    attempt.effectiveHUDIsCommand = effectiveIsCommand
                    self.hudPhase = .recording(isCommand: effectiveIsCommand, style: attempt.resolvedStyle)
                    self.hud.reposition()
                }
            }
        }
    }

    private func ensureDictationSessionStarted(for attempt: DictationAttempt, triggeredByCommit: Bool) {
        let sessionID = attempt.sessionID
        guard lifecycleCoordinator.activeSessionID == sessionID,
              activeDictationAttempt === attempt,
              attempt.sessionStartTask == nil,
              attempt.activeSession == nil,
              !attempt.consumedPCMStream
        else { return }

        if !triggeredByCommit {
            guard lifecycleCoordinator.authorizeQueueStartSessionCreation(sessionID: sessionID) else { return }
        }

        attempt.consumedPCMStream = true
        lifecycleCoordinator.hasSessionStartTask = true

        let engineRef = engine
        let earlyTelemetry = DictationStartupTelemetry(
            pressAt: attempt.pressContext.pressedAt,
            micOpenStartedAt: attempt.micOpenStartedAt,
            captureReport: attempt.metricsBox.snapshot(),
            hudShownAt: attempt.hudShownAt
        )
        let onPreview: @Sendable (String, Int) -> Void = { [weak self] text, lockedCount in
            Task { @MainActor in
                guard let self, self.lifecycleCoordinator.activeSessionID == sessionID else { return }
                self.livePreview = text
                self.pipelinedClauses = lockedCount
                if self.hudPhase != .hidden {
                    self.hud.reposition()
                }
            }
        }
        let onStatus: @Sendable (RuntimeStatusSource, String) -> Void = { [weak self] source, msg in
            Task { @MainActor in
                guard let self, self.lifecycleCoordinator.activeSessionID == sessionID else { return }
                let cleaned: String? = msg.isEmpty ? nil : msg
                switch source {
                case .asr: self.asrStatusText = cleaned
                case .llm: self.llmStatusText = cleaned
                }
                self.updateWarmupStatusText()
            }
        }
        let startTask = Task<NativeDictationSession, Error> {
            try await engineRef.startDictationSession(
                mode: attempt.initialMode,
                style: attempt.resolvedStyle,
                useClausePipeline: attempt.usePipeline,
                selectedText: "",
                context: attempt.defaultContextSummary,
                pcmStream: attempt.pcmStream,
                onPreview: onPreview,
                onStatus: onStatus,
                fallbackMode: attempt.fallbackMode,
                contextBox: attempt.contextBox,
                startupTelemetry: earlyTelemetry,
                coldLLMGate: attempt.coldLLMGate
            )
        }
        attempt.sessionStartTask = startTask

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let sess = try await startTask.value
                // If commitDictation() already took ownership and finished committing, leave it alone.
                if attempt.isCommitted {
                    return
                }
                // Single leak-proof ownership rule:
                // - If stale OR cancelled/aborted, cancel immediately.
                // - If still current AND not cancelled/aborted, ALWAYS attach `sess` even while
                //   commitDictation() is awaiting drain (`isClaimed == true` / `isRecording == false`).
                guard self.lifecycleCoordinator.activeSessionID == sessionID,
                      self.activeDictationAttempt === attempt,
                      !attempt.isCancelledOrAborted
                else {
                    await sess.cancel()
                    return
                }
                if attempt.activeCommitTask == nil {
                    attempt.activeSession = sess
                    attempt.sessionStartTask = nil
                    self.lifecycleCoordinator.hasSessionStartTask = false
                    self.lifecycleCoordinator.hasActiveSession = true
                }
            } catch is CancellationError {
                guard !attempt.isClaimed,
                      !attempt.isCancelledOrAborted,
                      self.lifecycleCoordinator.activeSessionID == sessionID,
                      self.activeDictationAttempt === attempt,
                      self.isRecording
                else { return }
                await self.cancelAttemptStartState(attempt, errorMessage: nil)
            } catch {
                guard !attempt.isClaimed,
                      !attempt.isCancelledOrAborted,
                      self.lifecycleCoordinator.activeSessionID == sessionID,
                      self.activeDictationAttempt === attempt,
                      self.isRecording
                else { return }
                await self.cancelAttemptStartState(attempt, errorMessage: error.localizedDescription)
            }
        }
    }

    /// Synchronously marks `attempt` cancelled/aborted, cancels `contextBox`, `coldLLMGate`,
    /// `sessionStartTask`, and `activeCommitTask`, detaches `activeSession`, and spawns a
    /// non-blocking watcher so an in-flight `startTask` returning a session is always cancelled.
    private func cleanupDictationAttemptSync(_ attempt: DictationAttempt) -> NativeDictationSession? {
        attempt.isCancelledOrAborted = true
        attempt.isClaimed = true
        attempt.lifecycleAllowsPresentation = false
        attempt.contextBox.cancel()
        attempt.coldLLMGate?.cancel()
        lifecycleCoordinator.cancel(sessionID: attempt.sessionID)
        lifecycleCoordinator.activeSessionID &+= 1
        let startTask = attempt.sessionStartTask
        attempt.sessionStartTask = nil
        startTask?.cancel()
        let commitTask = attempt.activeCommitTask
        attempt.activeCommitTask = nil
        commitTask?.cancel()
        let sess = attempt.activeSession
        attempt.activeSession = nil
        if activeDictationAttempt === attempt {
            activeDictationAttempt = nil
        }
        if let startTask {
            Task {
                if let unclaimed = try? await startTask.value {
                    await unclaimed.cancel()
                }
            }
        }
        return sess
    }

    private func cancelAttemptStartState(_ attempt: DictationAttempt, errorMessage: String?) async {
        let sess = cleanupDictationAttemptSync(attempt)
        finishPCMSink(sinkID: attempt.sinkID, trailingChunk: nil)
        stopAudioIfOwned(by: attempt.audioOwnerID, sessionToken: attempt.sinkID)
        isRecording = false
        clearDictationStatusText()
        hotkeyManager.resetSessionState(cancelActiveColdGate: true)
        if let sess {
            await sess.cancel()
        }
        if let errorMessage {
            showErrorToast(errorMessage)
        } else if attempt.didShowHUD || hudPhase != .hidden {
            hudPhase = .hidden
            hud.hide()
        }
    }

    func commitDictation(releasedAt: Double = CFAbsoluteTimeGetCurrent()) async {
        guard isRecording, let attempt = activeDictationAttempt else { return }
        let sessionID = attempt.sessionID
        attempt.coldLLMGate?.markReleased(at: releasedAt)
        guard lifecycleCoordinator.beginCommit(sessionID: sessionID) else { return }

        CrashDiagnostics.breadcrumb("commitDictation.start")
        // Synchronously claim ownership while keeping `activeDictationAttempt` reachable for Tap 2 / Esc.
        attempt.isClaimed = true
        attempt.lifecycleAllowsPresentation = false
        isRecording = false
        isFinalizing = true
        // Detach without cancelling `attempt.coldLLMGate` so Menu Bar "Stop & Paste" during a
        // held hotkey never cancels cold Stage-2 LLM launch for this committing dictation.
        hotkeyManager.resetSessionState(cancelActiveColdGate: false, detachGate: attempt.coldLLMGate)

        if attempt.didShowHUD {
            let hudIsCommand = attempt.contextBox.peek().map { $0.effectiveMode == "command" } ?? attempt.effectiveHUDIsCommand
            hudPhase = .finalizing(isCommand: hudIsCommand)
            hud.reposition()
        }

        // Single owner bounded drain + sink finish scoped to this attempt's sink token.
        CrashDiagnostics.breadcrumb("commitDictation.audioStop")
        let (finalTail, drainTimedOut) = await audio.stopAndDrainTailWithStatusAsync(
            sessionToken: attempt.sinkID,
            timeoutSeconds: 1.5
        )
        let totalBytes = finishPCMSink(sinkID: attempt.sinkID, trailingChunk: finalTail)
        guard lifecycleCoordinator.activeSessionID == sessionID,
              activeDictationAttempt === attempt,
              !attempt.isCancelledOrAborted
        else { return }
        CrashDiagnostics.breadcrumb("commitDictation.awaitSession")

        let hasSessionOrTask = (attempt.activeSession != nil || attempt.sessionStartTask != nil)
        let decision = lifecycleCoordinator.decidePostDrainAction(
            capturedBytes: totalBytes,
            minimumBytes: 1600,
            drainTimedOut: drainTimedOut,
            hasSessionOrTask: hasSessionOrTask
        )

        switch decision {
        case .abortMicBusy, .abortNoAudio, .abortTooShort:
            let sess = cleanupDictationAttemptSync(attempt)
            clearDictationStatusText()
            // Clear finalizing flag BEFORE showing toast so showErrorToast displays a standalone toast.
            isFinalizing = false
            if attempt.didShowHUD {
                hudPhase = .hidden
                hud.hide()
            }
            if let sess {
                await sess.cancel()
            }
            let message: String
            switch decision {
            case .abortMicBusy:
                message = "Microphone busy — please try again"
            case .abortNoAudio:
                message = "No audio captured — check your microphone"
            default:
                message = "Recording too short — hold hotkey longer"
            }
            showErrorToast(message)
            return

        case .commit(let needsLateSessionCreation):
            if needsLateSessionCreation {
                guard lifecycleCoordinator.authorizeCommitLateSessionCreation(
                    sessionID: sessionID,
                    capturedBytes: totalBytes,
                    minimumBytes: 1600
                ) else {
                    let sess = cleanupDictationAttemptSync(attempt)
                    clearDictationStatusText()
                    isFinalizing = false
                    if attempt.didShowHUD {
                        hudPhase = .hidden
                        hud.hide()
                    }
                    if let sess {
                        await sess.cancel()
                    }
                    return
                }
                ensureDictationSessionStarted(for: attempt, triggeredByCommit: true)
            }

            let hudIsCommand = attempt.contextBox.peek().map { $0.effectiveMode == "command" } ?? attempt.effectiveHUDIsCommand
            if !attempt.didShowHUD {
                attempt.hudShownAt = CFAbsoluteTimeGetCurrent()
                attempt.didShowHUD = true
                hudPhase = .finalizing(isCommand: hudIsCommand)
                hud.show()
            } else {
                hudPhase = .finalizing(isCommand: hudIsCommand)
                hud.reposition()
            }
        }

        // Obtain the session, awaiting cold startup / model download if still in progress.
        let sess: NativeDictationSession
        if let ready = attempt.activeSession {
            attempt.activeSession = nil
            lifecycleCoordinator.hasActiveSession = false
            sess = ready
        } else if let pendingTask = attempt.sessionStartTask {
            do {
                let started = try await pendingTask.value
                guard lifecycleCoordinator.activeSessionID == sessionID,
                      activeDictationAttempt === attempt,
                      !attempt.isCancelledOrAborted
                else {
                    await started.cancel()
                    return
                }
                attempt.sessionStartTask = nil
                attempt.activeSession = nil
                lifecycleCoordinator.hasSessionStartTask = false
                sess = started
            } catch is CancellationError {
                guard lifecycleCoordinator.activeSessionID == sessionID,
                      activeDictationAttempt === attempt,
                      !attempt.isCancelledOrAborted
                else { return }
                let stale = cleanupDictationAttemptSync(attempt)
                clearDictationStatusText()
                isFinalizing = false
                hudPhase = .hidden
                hud.hide()
                if let stale {
                    await stale.cancel()
                }
                return
            } catch {
                guard lifecycleCoordinator.activeSessionID == sessionID,
                      activeDictationAttempt === attempt,
                      !attempt.isCancelledOrAborted
                else { return }
                let stale = cleanupDictationAttemptSync(attempt)
                clearDictationStatusText()
                isFinalizing = false
                if let stale {
                    await stale.cancel()
                }
                showErrorToast("Dictation failed: \(error.localizedDescription)")
                await refreshStatus()
                return
            }
        } else {
            let stale = cleanupDictationAttemptSync(attempt)
            clearDictationStatusText()
            isFinalizing = false
            hudPhase = .hidden
            hud.hide()
            if let stale {
                await stale.cancel()
            }
            return
        }

        attempt.activeSession = sess
        lifecycleCoordinator.hasActiveSession = true
        let finalTelemetry = DictationStartupTelemetry(
            pressAt: attempt.pressContext.pressedAt,
            micOpenStartedAt: attempt.micOpenStartedAt,
            captureReport: attempt.metricsBox.snapshot(),
            hudShownAt: attempt.hudShownAt
        )
        CrashDiagnostics.breadcrumb("commitDictation.sessCommit")
        let commitTask = Task<DictationResult, Error> {
            try await sess.commit(startupTelemetry: finalTelemetry)
        }
        attempt.activeCommitTask = commitTask

        do {
            let result = try await commitTask.value
            guard lifecycleCoordinator.activeSessionID == sessionID,
                  activeDictationAttempt === attempt,
                  !attempt.isCancelledOrAborted
            else { return }
            CrashDiagnostics.breadcrumb("commitDictation.paste")
            attempt.isCommitted = true
            attempt.contextBox.cancel()
            attempt.activeCommitTask = nil
            attempt.activeSession = nil
            lifecycleCoordinator.hasActiveSession = false
            lifecycleCoordinator.phase = .idle
            activeDictationAttempt = nil
            isFinalizing = false
            clearDictationStatusText()

            let cleanText = result.cleanText.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanText.isEmpty {
                hudPhase = .hidden
                hud.hide()
            } else {
                let pasted = ContextAndPaste.pasteText(cleanText)
                let secStr = String(format: "%.2fs", result.releaseE2EMS / 1000.0)
                let badge = pasted ? "Pasted · \(secStr)" : "Copied · \(secStr) (⌘V)"
                if soundCueEnabled {
                    playReadyCue()
                }
                showDoneToast(badge)
            }
            CrashDiagnostics.breadcrumb("commitDictation.done")
            await refreshStatus()
        } catch is CancellationError {
            guard lifecycleCoordinator.activeSessionID == sessionID,
                  activeDictationAttempt === attempt,
                  !attempt.isCancelledOrAborted
            else { return }
            attempt.isCommitted = true
            attempt.contextBox.cancel()
            attempt.activeCommitTask = nil
            attempt.activeSession = nil
            lifecycleCoordinator.hasActiveSession = false
            lifecycleCoordinator.phase = .idle
            activeDictationAttempt = nil
            isFinalizing = false
            clearDictationStatusText()
            hudPhase = .hidden
            hud.hide()
        } catch {
            guard lifecycleCoordinator.activeSessionID == sessionID,
                  activeDictationAttempt === attempt,
                  !attempt.isCancelledOrAborted
            else { return }
            attempt.isCommitted = true
            attempt.contextBox.cancel()
            attempt.activeCommitTask = nil
            attempt.activeSession = nil
            lifecycleCoordinator.hasActiveSession = false
            lifecycleCoordinator.phase = .idle
            activeDictationAttempt = nil
            isFinalizing = false
            clearDictationStatusText()
            showErrorToast("Dictation failed: \(error.localizedDescription)")
            await refreshStatus()
        }
    }

    func cancelDictation() async {
        guard isRecording || isFinalizing || activeDictationAttempt != nil else {
            return
        }
        let attempt = activeDictationAttempt
        let sess: NativeDictationSession?
        let cancelledSessionID: UInt64
        if let attempt {
            sess = cleanupDictationAttemptSync(attempt)
            cancelledSessionID = lifecycleCoordinator.activeSessionID
        } else {
            lifecycleCoordinator.activeSessionID &+= 1
            cancelledSessionID = lifecycleCoordinator.activeSessionID
            sess = nil
        }
        isRecording = false
        isFinalizing = false
        hotkeyManager.resetSessionState(cancelActiveColdGate: true)
        stopAudioIfOwned(by: attempt?.audioOwnerID, sessionToken: attempt?.sinkID)
        if let sinkID = attempt?.sinkID {
            finishPCMSink(sinkID: sinkID, trailingChunk: nil)
        }
        clearDictationStatusText()
        if let sess {
            await sess.cancel()
        }
        if lifecycleCoordinator.activeSessionID == cancelledSessionID
            && !isRecording && !isFinalizing && !isLongRecording && !isLongFinalizing
        {
            clearHUDNotice()
            hudPhase = .hidden
            hud.hide()
        }
    }

    private func showDoneToast(_ summary: String) {
        if isDictating {
            // Never replace or hide an active recording/finalizing HUD with a transient toast.
            hudBannerNotice = (text: summary, isError: false)
            hud.reposition()
            hideBannerTask?.cancel()
            hideBannerTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled else { return }
                self.hudBannerNotice = nil
                if self.hudPhase != .hidden {
                    self.hud.reposition()
                }
            }
            return
        }
        hudPhase = .done(summary: summary)
        hud.show()
        hideToastTask?.cancel()
        hideToastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 950_000_000)
            guard !Task.isCancelled, !self.isDictating else { return }
            self.hudPhase = .hidden
            self.hud.hide()
        }
    }

    private func showErrorToast(_ message: String) {
        lastError = message
        if isDictating {
            hudBannerNotice = (text: message, isError: true)
            hud.reposition()
            hideBannerTask?.cancel()
            hideBannerTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_600_000_000)
                guard !Task.isCancelled else { return }
                self.hudBannerNotice = nil
                if self.hudPhase != .hidden {
                    self.hud.reposition()
                }
            }
            return
        }
        hudPhase = .error(message: message)
        hud.show()
        hideToastTask?.cancel()
        hideToastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled, !self.isDictating else { return }
            self.hudPhase = .hidden
            self.hud.hide()
        }
    }

    private func playReadyCue() {
        if let sound = NSSound(named: NSSound.Name("Tink")) {
            sound.volume = 0.35
            sound.play()
        }
    }

    func copyHistoryItem(_ item: HistoryItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.clean_text, forType: .string)
        showDoneToast("Copied from history")
    }

    func copyTextToClipboard(_ text: String, label: String = "Copied") {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(trimmed, forType: .string)
        showDoneToast(label)
    }

    // MARK: - Long Recording & Transcript Sessions

    func toggleLongRecording() async {
        if isLongRecording {
            await stopLongRecording()
        } else if !isLongFinalizing {
            await beginLongRecording()
        }
    }

    func beginLongRecording(pressContext: HotkeyPressContext? = nil) async {
        guard !isLongRecording, !isLongFinalizing, !isStartingLongRecording else {
            pressContext?.coldLLMGate?.cancel()
            return
        }
        isStartingLongRecording = true
        defer { isStartingLongRecording = false }

        // If Tap 1 of a double-tap briefly started/committed a short dictation, cancel it cleanly.
        if isRecording || isFinalizing || activeDictationAttempt != nil {
            await cancelDictation()
        }
        // Re-check after awaiting `cancelDictation()` in case another session started concurrently.
        guard !isLongRecording, !isLongFinalizing, !isRecording, !isFinalizing else {
            pressContext?.coldLLMGate?.cancel()
            return
        }

        CrashDiagnostics.breadcrumb("beginLongRecording.start")
        hideToastTask?.cancel()
        hideToastTask = nil
        clearHUDNotice()
        if hudPhase != .hidden {
            hudPhase = .hidden
            hud.hide()
        }
        lastError = nil

        if !ContextAndPaste.microphoneAuthorized() {
            pressContext?.coldLLMGate?.cancel()
            hotkeyManager.isLongRecordingMode = false
            hotkeyManager.resetSessionState()
            ContextAndPaste.requestMicrophonePermission { [weak self] granted in
                self?.hasMicPermission = granted
                if !granted {
                    self?.showErrorToast("Grant Microphone permission in System Settings")
                }
            }
            return
        }

        let genID = longListState.advanceLiveGeneration()
        syncLongSessionState()

        activeLongSession = nil
        longSessionStartTask = nil
        activeLongPartialText = ""
        activeLongElapsedS = 0
        activeLongSilenceCountdownS = nil
        livePreview = ""
        audioLevel = 0
        clearDictationStatusText()

        let micOpenStartedAt = CFAbsoluteTimeGetCurrent()
        let (pcmStream, sinkID) = installPCMSink()
        let audioOwnerID = claimAudioOwner()
        lifecycleCoordinator.activeLongSinkID = sinkID
        activeLongSinkID = sinkID
        pendingLongPCMStream = pcmStream
        pendingLongGenID = genID
        pendingLongStopClaimed = false
        clearHUDNotice()

        // Keep HUD hidden and defer start cue until microphone capture reports READY.
        isLongRecording = true
        isLongPaused = false
        hotkeyManager.isLongRecordingMode = true

        let metricsBox = AudioStartupMetricsBox(openStartedAt: micOpenStartedAt, sampleRate: 16_000)
        isOpeningLongMic = true
        let startReport: AudioCaptureStartReport
        do {
            startReport = try await audio.startAsync(
                sessionToken: sinkID,
                readinessTimeoutSeconds: 0.25,
                metricsBox: metricsBox
            )
            isOpeningLongMic = false
        } catch is CancellationError {
            isOpeningLongMic = false
            if pendingLongStopClaimed && pendingLongGenID == genID {
                return
            }
            pendingLongPCMStream = nil
            pendingLongGenID = nil
            finishPCMSink(sinkID: sinkID, trailingChunk: nil)
            if self.longSessionGenID == genID && self.isLongRecording {
                self.isLongRecording = false
                self.isLongPaused = false
                self.activeLongSinkID = nil
                self.lifecycleCoordinator.activeLongSinkID = nil
                self.hotkeyManager.isLongRecordingMode = false
                self.hudPhase = .hidden
                self.hud.hide()
            }
            return
        } catch {
            isOpeningLongMic = false
            if pendingLongStopClaimed && pendingLongGenID == genID {
                return
            }
            pendingLongPCMStream = nil
            pendingLongGenID = nil
            finishPCMSink(sinkID: sinkID, trailingChunk: nil)
            if self.longSessionGenID == genID && self.isLongRecording {
                self.isLongRecording = false
                self.isLongPaused = false
                self.activeLongSinkID = nil
                self.lifecycleCoordinator.activeLongSinkID = nil
                self.hotkeyManager.isLongRecordingMode = false
                self.showErrorToast(error.localizedDescription)
            }
            return
        }

        if pendingLongStopClaimed && pendingLongGenID == genID {
            return
        }
        guard self.longSessionGenID == genID, self.isLongRecording else {
            pendingLongPCMStream = nil
            pendingLongGenID = nil
            stopAudioIfOwned(by: audioOwnerID, sessionToken: sinkID)
            finishPCMSink(sinkID: sinkID, trailingChunk: nil)
            return
        }

        pendingLongPCMStream = nil
        pendingLongGenID = nil
        let hudShownAt = CFAbsoluteTimeGetCurrent()
        hudPhase = .longRecording(isPaused: false)
        hud.show()
        if soundCueEnabled {
            playStartCue()
        }

        let telemetry = DictationStartupTelemetry(
            pressAt: pressContext?.pressedAt ?? micOpenStartedAt,
            micOpenStartedAt: micOpenStartedAt,
            captureReport: startReport,
            hudShownAt: hudShownAt
        )
        CrashDiagnostics.breadcrumb("longRecording.ready \(telemetry.toTimingsDict())")

        let engineRef = engine
        let silenceTimeoutS = longSilenceTimeout.seconds
        let onUpdate: @Sendable (LongRecordingUpdate) -> Void = { [weak self] update in
            Task { @MainActor in
                guard let self,
                      self.longSessionGenID == genID,
                      self.isLongRecording || self.isLongFinalizing
                else { return }
                guard self.longListState.applyLiveUpdate(
                    genID: genID,
                    revision: update.revision,
                    record: update.record
                ) else { return }
                self.syncLongSessionState()
                self.activeLongPartialText = update.livePartialText
                self.activeLongElapsedS = update.elapsedSeconds
                if self.activeLongSilenceCountdownS != update.silenceCountdownSeconds {
                    self.activeLongSilenceCountdownS = update.silenceCountdownSeconds
                    self.hud.reposition()
                }
                let hudText = update.livePartialText.isEmpty
                    ? (update.record.segments.last?.text ?? "")
                    : update.livePartialText
                if self.livePreview != hudText {
                    self.livePreview = hudText
                    self.hud.reposition()
                }
            }
        }
        let onStatus: @Sendable (RuntimeStatusSource, String) -> Void = { [weak self] source, msg in
            Task { @MainActor in
                guard let self, self.longSessionGenID == genID else { return }
                let cleaned: String? = msg.isEmpty ? nil : msg
                switch source {
                case .asr: self.asrStatusText = cleaned
                case .llm: self.llmStatusText = cleaned
                }
                self.updateWarmupStatusText()
            }
        }
        let onSilenceAutoStop: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, self.longSessionGenID == genID, self.isLongRecording else { return }
                await self.stopLongRecording(autoStoppedBySilence: true)
            }
        }

        let startTask = Task<LongRecordingSession, Error> {
            try await engineRef.startLongRecordingSession(
                pcmStream: pcmStream,
                silenceAutoStopSeconds: silenceTimeoutS,
                onUpdate: onUpdate,
                onStatus: onStatus,
                onSilenceAutoStop: onSilenceAutoStop
            )
        }
        longSessionStartTask = startTask

        do {
            let sess = try await startTask.value
            guard self.longSessionGenID == genID else {
                _ = await sess.finish()
                return
            }
            if self.isLongRecording {
                self.activeLongSession = sess
                self.longSessionStartTask = nil
                if self.isLongPaused {
                    await sess.pause()
                }
                let rec = await sess.currentRecord()
                self.selectedLongSessionID = rec.id
            }
        } catch is CancellationError {
            if self.longSessionGenID == genID && self.isLongRecording {
                self.longSessionStartTask = nil
                self.finishPCMSink(sinkID: sinkID, trailingChunk: nil)
                self.stopAudioIfOwned(by: audioOwnerID, sessionToken: sinkID)
                self.activeLongSinkID = nil
                self.lifecycleCoordinator.activeLongSinkID = nil
                self.isLongRecording = false
                self.isLongPaused = false
                self.hotkeyManager.isLongRecordingMode = false
                self.clearDictationStatusText()
                self.hudPhase = .hidden
                self.hud.hide()
            }
        } catch {
            if self.longSessionGenID == genID && self.isLongRecording {
                self.longSessionStartTask = nil
                self.finishPCMSink(sinkID: sinkID, trailingChunk: nil)
                self.stopAudioIfOwned(by: audioOwnerID, sessionToken: sinkID)
                self.activeLongSinkID = nil
                self.lifecycleCoordinator.activeLongSinkID = nil
                self.isLongRecording = false
                self.isLongPaused = false
                self.hotkeyManager.isLongRecordingMode = false
                self.clearDictationStatusText()
                self.showErrorToast("Long recording failed: \(error.localizedDescription)")
            }
        }
    }

    func toggleLongRecordingPause() async {
        guard isLongRecording, !isLongFinalizing, !isTogglingLongPause, !isOpeningLongMic else { return }
        guard let sinkID = activeLongSinkID else { return }
        let genID = longSessionGenID
        isTogglingLongPause = true
        defer { isTogglingLongPause = false }

        if isLongPaused {
            let resumeAudioOwnerID = claimAudioOwner()
            do {
                _ = try await audio.startAsync(sessionToken: sinkID)
            } catch {
                if longSessionGenID == genID, isLongRecording, !isLongFinalizing {
                    showErrorToast("Failed to resume microphone: \(error.localizedDescription)")
                }
                return
            }
            guard longSessionGenID == genID, isLongRecording, !isLongFinalizing else {
                stopAudioIfOwned(by: resumeAudioOwnerID, sessionToken: sinkID)
                return
            }
            isLongPaused = false
            hudPhase = .longRecording(isPaused: false)
            hud.reposition()
            await activeLongSession?.resume()
        } else {
            // Flush tail directly on pcmQueue in strict FIFO order before marking paused.
            let flushOK = await audio.stopAndFlushTailToCallbackWithStatusAsync(
                sessionToken: sinkID,
                timeoutSeconds: 1.5
            )
            guard longSessionGenID == genID, isLongRecording, !isLongFinalizing else { return }
            audioLevel = 0
            isLongPaused = true
            hudPhase = .longRecording(isPaused: true)
            hud.reposition()
            await activeLongSession?.pause()
            if !flushOK {
                showErrorToast("Microphone pause timed out — stop recording if audio stalls")
            }
        }
    }

    func stopLongRecording(autoStoppedBySilence: Bool = false) async {
        guard isLongRecording else { return }
        CrashDiagnostics.breadcrumb("stopLongRecording.start")
        let genID = longSessionGenID
        let sinkID = activeLongSinkID
        let wasOpeningMic = isOpeningLongMic
        let claimedStream: AsyncStream<Data>? = wasOpeningMic ? pendingLongPCMStream : nil
        if wasOpeningMic {
            pendingLongStopClaimed = true
            pendingLongPCMStream = nil
            isOpeningLongMic = false
        }
        activeLongSinkID = nil
        lifecycleCoordinator.activeLongSinkID = nil
        _ = claimAudioOwner() // Supersedes any in-flight resume attempt
        isLongRecording = false
        isLongPaused = false
        isLongFinalizing = true
        activeLongSilenceCountdownS = nil
        hotkeyManager.isLongRecordingMode = false
        audioLevel = 0
        clearHUDNotice()
        if hudPhase != .hidden {
            hudPhase = .longFinalizing
            hud.reposition()
        }

        // Flush remaining mic tail directly on pcmQueue (FIFO), then close the stream.
        let flushOK = await audio.stopAndFlushTailToCallbackWithStatusAsync(
            sessionToken: sinkID,
            timeoutSeconds: 1.5
        )
        guard longSessionGenID == genID else { return }
        let totalBytes = finishPCMSink(sinkID: sinkID, trailingChunk: nil)
        if wasOpeningMic && pendingLongGenID == genID {
            pendingLongGenID = nil
            pendingLongStopClaimed = false
        }

        let sess: LongRecordingSession?
        var startFailureMessage: String?
        if let ready = activeLongSession {
            activeLongSession = nil
            sess = ready
        } else if let pending = longSessionStartTask {
            longSessionStartTask = nil
            do {
                sess = try await pending.value
            } catch {
                sess = nil
                startFailureMessage = error.localizedDescription
            }
        } else if wasOpeningMic, totalBytes >= 1600, let streamToSave = claimedStream {
            // Stopped before readiness finished, but enough PCM was already captured — save it.
            hudPhase = .longFinalizing
            hud.show()
            let engineRef = engine
            do {
                sess = try await engineRef.startLongRecordingSession(
                    pcmStream: streamToSave,
                    silenceAutoStopSeconds: 0,
                    onUpdate: { _ in },
                    onStatus: nil,
                    onSilenceAutoStop: nil
                )
            } catch {
                sess = nil
                startFailureMessage = error.localizedDescription
            }
        } else {
            sess = nil
        }

        guard let sess else {
            longListState.advanceLiveGeneration()
            syncLongSessionState()
            isLongFinalizing = false
            activeLongPartialText = ""
            activeLongElapsedS = 0
            clearDictationStatusText()
            clearHUDNotice()
            if let msg = startFailureMessage {
                showErrorToast("Long recording failed: \(msg)")
            } else if wasOpeningMic && !flushOK {
                showErrorToast("Microphone stop timed out — please try again")
            } else {
                hudPhase = .hidden
                hud.hide()
            }
            return
        }

        if hudPhase == .hidden {
            hudPhase = .longFinalizing
            hud.show()
        }

        let saved = await sess.finish()
        let finishFailure = await sess.failureReason
        guard longSessionGenID == genID else { return }

        // Advance generation so no late-arriving async `onUpdate` task can resurrect `activeLongSessionRecord`.
        longListState.advanceLiveGeneration()
        longListState.upsert(saved)
        syncLongSessionState()
        isLongFinalizing = false
        activeLongPartialText = ""
        activeLongElapsedS = 0
        activeLongSilenceCountdownS = nil
        livePreview = ""
        clearDictationStatusText()
        clearHUDNotice()

        selectedLongSessionID = saved.id

        if saved.status == "failed" || finishFailure != nil {
            showErrorToast(finishFailure ?? "Failed to save recording cleanly")
        } else {
            if soundCueEnabled {
                playReadyCue()
            }
            let toast = autoStoppedBySilence
                ? "Auto-stopped (silence) · \(saved.formattedDuration)"
                : "Transcript saved · \(saved.formattedDuration)"
            showDoneToast(toast)
        }
        await refreshStatus()
        await refreshLongSessions()
    }

    func refreshLongSessions() async {
        let token = longListState.beginRefresh()
        let fetched = await engine.listLongSessionsAsync(limit: 100)
        guard longListState.applyRefresh(token: token, fetched: fetched) else { return }
        syncLongSessionState()
        if selectedLongSessionID == nil {
            selectedLongSessionID = fetched.first?.id
        }
    }

    func openLongRecordingsWindow(selectID: String? = nil) {
        onRequestClosePopover?()
        if let selectID {
            selectedLongSessionID = selectID
        } else if let liveID = activeLongSessionRecord?.id {
            selectedLongSessionID = liveID
        }
        longRecordingsWindow.show()
    }

    @discardableResult
    func renameLongSession(id: String, title: String) async -> LongSessionRenameOutcome {
        guard longListState.canStartRename(id: id) else {
            let msg = "Another action is in progress for this session"
            showErrorToast(msg)
            return .failed(msg)
        }
        longListState.renamingIDs.insert(id)
        syncLongSessionState()
        defer {
            longListState.renamingIDs.remove(id)
            syncLongSessionState()
        }

        let currentRow = longListState.sessions.first(where: { $0.id == id })
        let isLiveTarget = (longListState.activeLiveRecord?.id == id) || (currentRow?.isLive == true)

        if isLiveTarget {
            if isLongFinalizing {
                let msg = "Wait for recording to finish saving before renaming"
                showErrorToast(msg)
                return .failed(msg)
            }
            let expectedGenID = longSessionGenID
            var live = activeLongSession
            if live == nil, let startTask = longSessionStartTask {
                live = try? await startTask.value
            }
            guard let live,
                  await live.sessionID == id,
                  longSessionGenID == expectedGenID,
                  !isLongFinalizing
            else {
                let msg = isLongFinalizing
                    ? "Wait for recording to finish saving before renaming"
                    : "Recording session is not ready to rename"
                showErrorToast(msg)
                return .failed(msg)
            }

            let result = await live.updateTitle(title)
            switch result {
            case .updated(let updated, let rev, let changed):
                if longSessionGenID == expectedGenID {
                    longListState.applyLiveUpdate(genID: expectedGenID, revision: rev, record: updated)
                    syncLongSessionState()
                    return changed ? .renamed(updated) : .unchanged(updated)
                } else {
                    await refreshLongSessions()
                    let latest = longListState.sessions.first(where: { $0.id == id }) ?? updated
                    return changed ? .renamed(latest) : .unchanged(latest)
                }
            case .failed:
                let msg = "Failed to rename session"
                showErrorToast(msg)
                return .failed(msg)
            case .notActive:
                if isLongFinalizing {
                    let msg = "Wait for recording to finish saving before renaming"
                    showErrorToast(msg)
                    return .failed(msg)
                }
                // Fall through to archived path (which enforces allowLive: false).
            }
        }

        guard let existing = longListState.sessions.first(where: { $0.id == id }) else {
            let msg = "Session no longer exists"
            showErrorToast(msg)
            return .failed(msg)
        }
        if title == existing.title {
            return .unchanged(existing)
        }
        guard let normalized = LongRecordingRecord.normalizedTitle(title) else {
            let msg = "Title cannot be empty"
            showErrorToast(msg)
            return .failed(msg)
        }
        if normalized == existing.title {
            return .unchanged(existing)
        }
        guard let updated = await engine.renameLongSessionAsync(id: id, title: title) else {
            let msg = "Failed to rename session"
            showErrorToast(msg)
            return .failed(msg)
        }
        guard let merged = longListState.mergeExistingRename(updated) else {
            let msg = "Session no longer exists"
            showErrorToast(msg)
            return .failed(msg)
        }
        syncLongSessionState()
        return .renamed(merged)
    }

    func deleteLongSession(id: String) async {
        guard activeLongSessionRecord?.id != id else { return }
        guard longListState.canStartDelete(id: id) else {
            showErrorToast("Wait for rename to finish before deleting")
            return
        }
        guard longPostProcessStatusByID[id] == nil else {
            showErrorToast("Wait for LLM processing to finish before deleting")
            return
        }
        longListState.deletingIDs.insert(id)
        defer { longListState.deletingIDs.remove(id) }

        if await engine.deleteLongSessionAsync(id: id) {
            longListState.removeSession(id: id)
            syncLongSessionState()
            if selectedLongSessionID == id {
                selectedLongSessionID = longSessions.first?.id
            }
        } else {
            showErrorToast("Failed to delete session")
        }
    }

    @discardableResult
    func combineLongSessions(
        ids: [String],
        title: String? = nil,
        deleteOriginals: Bool = false
    ) async -> LongRecordingRecord? {
        let uniqueIDs = Array(Set(ids))
        guard longListState.canStartCombine(ids: uniqueIDs) else {
            showErrorToast("Wait for rename to finish before combining")
            return nil
        }
        if uniqueIDs.contains(where: { longPostProcessStatusByID[$0] != nil }) {
            showErrorToast("Wait for LLM cleanup to finish before combining")
            return nil
        }
        longListState.combiningIDs.formUnion(uniqueIDs)
        defer { longListState.combiningIDs.subtract(uniqueIDs) }

        do {
            let result = try await engine.combineLongSessionsAsync(
                ids: uniqueIDs,
                title: title,
                deleteOriginals: deleteOriginals
            )
            longListState.applyCombine(
                combined: result.combined,
                deletedOriginalIDs: result.deletedOriginalIDs
            )
            syncLongSessionState()
            selectedLongSessionID = result.combined.id
            showDoneToast("Combined sessions · \(result.combined.formattedDuration)")
            await refreshLongSessions()
            return result.combined
        } catch {
            lastError = error.localizedDescription
            showErrorToast("Combine failed: \(error.localizedDescription)")
            return nil
        }
    }

    func cleanupLongSession(id: String) async {
        guard longPostProcessStatusByID[id] == nil else { return }
        longPostProcessStatusByID[id] = "Preparing LLM…"
        defer { longPostProcessStatusByID.removeValue(forKey: id) }

        do {
            let updated = try await engine.cleanupLongSession(id: id) { [weak self] status in
                Task { @MainActor in
                    self?.longPostProcessStatusByID[id] = status
                }
            }
            if longListState.mergeExistingPostProcess(updated) != nil {
                syncLongSessionState()
            }
            await refreshStatus()
        } catch {
            lastError = error.localizedDescription
            showErrorToast("Cleanup failed: \(error.localizedDescription)")
        }
    }

    private func syncLongSessionState() {
        if longSessions != longListState.sessions {
            longSessions = longListState.sessions
        }
        if activeLongSessionRecord != longListState.activeLiveRecord {
            activeLongSessionRecord = longListState.activeLiveRecord
        }
        if renamingLongSessionIDs != longListState.renamingIDs {
            renamingLongSessionIDs = longListState.renamingIDs
        }
    }

    private func playStartCue() {
        if let sound = NSSound(named: NSSound.Name("Pop")) {
            sound.volume = 0.28
            sound.play()
        }
    }

    // MARK: - Dictionary & Snippets

    private var recordingWindow: NSWindow?

    func openRecordingWindow() {
        onRequestClosePopover?()
        if recordingWindow?.isVisible != true {
            let host = NSHostingController(rootView: RecordingsView(store: engine.store))
            let window = NSWindow(contentViewController: host)
            window.title = "Murm — Recordings & Storage"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            recordingWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        recordingWindow?.makeKeyAndOrderFront(nil)
    }

    func openDictionaryWindow() {
        onRequestClosePopover?()
        dictionaryWindow.show()
    }

    func refreshVocabulary() async {
        async let terms = engine.listDictionaryAsync()
        async let snippets = engine.listSnippetsAsync()
        dictionaryTerms = await terms
        snippetsList = await snippets
    }

    func addDictionaryTerms(_ terms: [String], note: String = "") async {
        dictionaryTerms = await engine.addDictionaryTerms(terms, note: note)
        await refreshStatus()
    }

    func deleteDictionaryTerm(_ term: String) async {
        dictionaryTerms = await engine.removeDictionaryTerm(term)
        await refreshStatus()
    }

    func addSnippet(trigger: String, expansion: String) async {
        snippetsList = await engine.addSnippet(trigger: trigger, expansion: expansion)
        await refreshStatus()
    }

    func deleteSnippet(trigger: String) async {
        snippetsList = await engine.removeSnippet(trigger: trigger)
        await refreshStatus()
    }
}
