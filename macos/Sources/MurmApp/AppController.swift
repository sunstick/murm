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
    @Published var longPostProcessStatusByID: [String: String] = [:]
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

    // Synchronous FIFO sink written directly from AudioCapture's serial pcmQueue (no MainActor hop,
    // no actor reentrancy reordering).
    private let pcmSinkLock = OSAllocatedUnfairLock<AsyncStream<Data>.Continuation?>(initialState: nil)

    private var activeSession: NativeDictationSession?
    private var sessionStartTask: Task<NativeDictationSession, Error>?
    private var activeCommitTask: Task<DictationResult, Error>?
    private var activeLongSession: LongRecordingSession?
    private var longSessionStartTask: Task<LongRecordingSession, Error>?
    private var longSessionGenID: UInt64 = 0
    private var activeMode: String = "raw"
    private var activeStyle: String = "default"
    private var activeSelectedText: String = ""
    private var activeContext: String = ""
    private var isLoadingSettings = false
    private var isRecording = false
    private var isFinalizing = false
    private var dictationSessionID: UInt64 = 0
    private var hideToastTask: Task<Void, Never>?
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
        hotkeyManager.onPressStart = { [weak self] isCommand in
            Task { @MainActor in
                await self?.beginDictation(isCommand: isCommand)
            }
        }
        hotkeyManager.onReleaseCommit = { [weak self] in
            Task { @MainActor in
                await self?.commitDictation()
            }
        }
        hotkeyManager.onCancel = { [weak self] in
            Task { @MainActor in
                await self?.cancelDictation()
            }
        }
        hotkeyManager.onLongRecordStart = { [weak self] in
            Task { @MainActor in
                await self?.beginLongRecording()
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
        // arrive in exact chronological order with zero MainActor scheduling overhead.
        audio.onPCMChunk = { [weak self] pcm in
            guard let self, !pcm.isEmpty else { return }
            self.pcmSinkLock.withLock { cont in
                _ = cont?.yield(pcm)
            }
        }
    }

    private func finishPCMSink(trailingChunk: Data?) {
        let cont = pcmSinkLock.withLock { state -> AsyncStream<Data>.Continuation? in
            let current = state
            state = nil
            return current
        }
        if let trailingChunk, !trailingChunk.isEmpty {
            _ = cont?.yield(trailingChunk)
        }
        cont?.finish()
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

    func beginDictation(isCommand: Bool) async {
        guard !isRecording, !isFinalizing, !isLongRecording, !isLongFinalizing else { return }
        CrashDiagnostics.breadcrumb("beginDictation.start")
        hideToastTask?.cancel()
        lastError = nil

        if !ContextAndPaste.microphoneAuthorized() {
            hotkeyManager.resetSessionState()
            ContextAndPaste.requestMicrophonePermission { [weak self] granted in
                self?.hasMicPermission = granted
                if !granted {
                    self?.showErrorToast("Grant Microphone permission in System Settings")
                }
            }
            return
        }

        let bundleID = ContextAndPaste.frontmostBundleID()
        let resolvedStyle = ContextAndPaste.resolveStyle(choice: styleChoice, bundleID: bundleID)
        let appContext = ContextAndPaste.frontmostContextSummary()
        var effectiveMode = isCommand ? "command" : mode.rawValue
        var selected = ""
        if isCommand {
            selected = ContextAndPaste.readSelectedText()
            if selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Fall back gracefully to regular dictation if nothing is selected
                effectiveMode = mode.rawValue
            }
        }

        activeMode = effectiveMode
        activeStyle = resolvedStyle
        activeSelectedText = selected
        activeContext = appContext
        livePreview = ""
        pipelinedClauses = 0
        audioLevel = 0
        activeSession = nil
        sessionStartTask = nil
        clearDictationStatusText()

        dictationSessionID &+= 1
        let sessionID = dictationSessionID

        // Install a fresh FIFO AsyncStream sink before opening the mic so the very first PCM
        // chunk is captured in strict chronological order even while ASR cold-starts.
        let (pcmStream, pcmContinuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(6000))
        let previousCont = pcmSinkLock.withLock { state -> AsyncStream<Data>.Continuation? in
            let old = state
            state = pcmContinuation
            return old
        }
        previousCont?.finish()

        isRecording = true
        hudPhase = .recording(isCommand: effectiveMode == "command", style: resolvedStyle)
        hud.show()

        do {
            try await audio.startAsync()
        } catch is CancellationError {
            finishPCMSink(trailingChunk: nil)
            if self.dictationSessionID == sessionID && self.isRecording {
                isRecording = false
                hotkeyManager.resetSessionState()
                hudPhase = .hidden
                hud.hide()
            }
            return
        } catch {
            finishPCMSink(trailingChunk: nil)
            if self.dictationSessionID == sessionID && self.isRecording {
                isRecording = false
                hotkeyManager.resetSessionState()
                showErrorToast(error.localizedDescription)
            }
            return
        }

        // If user already released or cancelled while mic was opening, bail cleanly.
        guard self.dictationSessionID == sessionID, self.isRecording else {
            audio.stop()
            finishPCMSink(trailingChunk: nil)
            return
        }

        let engineRef = engine
        let usePipeline = clausePipelineEnabled && effectiveMode == "clean"
        let onPreview: @Sendable (String, Int) -> Void = { [weak self] text, lockedCount in
            Task { @MainActor in
                guard let self, self.dictationSessionID == sessionID else { return }
                self.livePreview = text
                self.pipelinedClauses = lockedCount
                self.hud.reposition()
            }
        }
        let onStatus: @Sendable (RuntimeStatusSource, String) -> Void = { [weak self] source, msg in
            Task { @MainActor in
                guard let self, self.dictationSessionID == sessionID else { return }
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
                mode: effectiveMode,
                style: resolvedStyle,
                useClausePipeline: usePipeline,
                selectedText: selected,
                context: appContext,
                pcmStream: pcmStream,
                onPreview: onPreview,
                onStatus: onStatus
            )
        }
        sessionStartTask = startTask

        do {
            let sess = try await startTask.value
            // If user cancelled while ASR was warming/connecting, tear down immediately.
            guard self.dictationSessionID == sessionID else {
                await sess.cancel()
                return
            }
            // Only attach if still recording; if commitDictation() already started, it owns `sess`.
            if self.isRecording {
                self.activeSession = sess
                self.sessionStartTask = nil
            }
        } catch is CancellationError {
            if self.dictationSessionID == sessionID && self.isRecording {
                self.sessionStartTask = nil
                self.finishPCMSink(trailingChunk: nil)
                self.audio.stop()
                self.isRecording = false
                self.clearDictationStatusText()
                self.hotkeyManager.resetSessionState()
                self.hudPhase = .hidden
                self.hud.hide()
            }
        } catch {
            if self.dictationSessionID == sessionID && self.isRecording {
                self.sessionStartTask = nil
                self.finishPCMSink(trailingChunk: nil)
                self.audio.stop()
                self.isRecording = false
                self.clearDictationStatusText()
                self.hotkeyManager.resetSessionState()
                self.showErrorToast(error.localizedDescription)
            }
        }
    }

    func commitDictation() async {
        guard isRecording else { return }
        CrashDiagnostics.breadcrumb("commitDictation.start")
        let sessionID = dictationSessionID
        isRecording = false
        isFinalizing = true
        hotkeyManager.resetSessionState()
        hudPhase = .finalizing(isCommand: activeMode == "command")
        hud.reposition()

        // Stop mic and drain final tail; AudioCapture guarantees all earlier onPCMChunk callbacks
        // have already returned before `stopAndDrainTailAsync()` completes.
        CrashDiagnostics.breadcrumb("commitDictation.audioStop")
        let finalTail = await audio.stopAndDrainTailAsync()
        guard dictationSessionID == sessionID else { return }
        finishPCMSink(trailingChunk: finalTail)
        CrashDiagnostics.breadcrumb("commitDictation.awaitSession")

        // Obtain the session, awaiting cold startup / model download if still in progress
        // (never silently dropping audio after a hard 15s cutoff; user can press Esc anytime).
        let sess: NativeDictationSession
        if let ready = activeSession {
            activeSession = nil
            sess = ready
        } else if let pendingTask = sessionStartTask {
            do {
                let started = try await pendingTask.value
                guard dictationSessionID == sessionID else {
                    await started.cancel()
                    return
                }
                sessionStartTask = nil
                activeSession = nil
                sess = started
            } catch is CancellationError {
                guard dictationSessionID == sessionID else { return }
                sessionStartTask = nil
                clearDictationStatusText()
                isFinalizing = false
                hudPhase = .hidden
                hud.hide()
                return
            } catch {
                guard dictationSessionID == sessionID else { return }
                sessionStartTask = nil
                clearDictationStatusText()
                isFinalizing = false
                showErrorToast("Dictation failed: \(error.localizedDescription)")
                await refreshStatus()
                return
            }
        } else {
            // Hotkey released before AudioCapture finished starting (<50ms tap).
            clearDictationStatusText()
            isFinalizing = false
            hudPhase = .hidden
            hud.hide()
            return
        }

        activeSession = sess
        CrashDiagnostics.breadcrumb("commitDictation.sessCommit")
        let commitTask = Task<DictationResult, Error> {
            try await sess.commit()
        }
        activeCommitTask = commitTask

        do {
            let result = try await commitTask.value
            guard dictationSessionID == sessionID else { return }
            CrashDiagnostics.breadcrumb("commitDictation.paste")
            activeCommitTask = nil
            activeSession = nil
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
            guard dictationSessionID == sessionID else { return }
            activeCommitTask = nil
            activeSession = nil
            isFinalizing = false
            clearDictationStatusText()
            hudPhase = .hidden
            hud.hide()
        } catch {
            guard dictationSessionID == sessionID else { return }
            activeCommitTask = nil
            activeSession = nil
            isFinalizing = false
            clearDictationStatusText()
            showErrorToast("Dictation failed: \(error.localizedDescription)")
            await refreshStatus()
        }
    }

    func cancelDictation() async {
        guard isRecording || isFinalizing || activeSession != nil || sessionStartTask != nil || activeCommitTask != nil else {
            return
        }
        dictationSessionID &+= 1
        isRecording = false
        isFinalizing = false
        hotkeyManager.resetSessionState()
        audio.stop()
        finishPCMSink(trailingChunk: nil)
        sessionStartTask?.cancel()
        sessionStartTask = nil
        activeCommitTask?.cancel()
        activeCommitTask = nil
        clearDictationStatusText()
        if let sess = activeSession {
            activeSession = nil
            await sess.cancel()
        }
        hudPhase = .hidden
        hud.hide()
    }

    private func showDoneToast(_ summary: String) {
        hudPhase = .done(summary: summary)
        hud.show()
        hideToastTask?.cancel()
        hideToastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 950_000_000)
            guard !Task.isCancelled else { return }
            self.hudPhase = .hidden
            self.hud.hide()
        }
    }

    private func showErrorToast(_ message: String) {
        lastError = message
        hudPhase = .error(message: message)
        hud.show()
        hideToastTask?.cancel()
        hideToastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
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

    func beginLongRecording() async {
        guard !isLongRecording, !isLongFinalizing else { return }
        // If Tap 1 of a double-tap briefly started/committed a short dictation, cancel it cleanly.
        if isRecording || isFinalizing {
            await cancelDictation()
        }

        CrashDiagnostics.breadcrumb("beginLongRecording.start")
        hideToastTask?.cancel()
        lastError = nil

        if !ContextAndPaste.microphoneAuthorized() {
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

        longSessionGenID &+= 1
        let genID = longSessionGenID

        activeLongSession = nil
        longSessionStartTask = nil
        activeLongSessionRecord = nil
        activeLongPartialText = ""
        activeLongElapsedS = 0
        activeLongSilenceCountdownS = nil
        livePreview = ""
        audioLevel = 0
        clearDictationStatusText()

        let (pcmStream, pcmContinuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(6000))
        let previousCont = pcmSinkLock.withLock { state -> AsyncStream<Data>.Continuation? in
            let old = state
            state = pcmContinuation
            return old
        }
        previousCont?.finish()

        isLongRecording = true
        isLongPaused = false
        hotkeyManager.isLongRecordingMode = true
        hudPhase = .longRecording(isPaused: false)
        hud.show()

        if soundCueEnabled {
            playStartCue()
        }

        do {
            try await audio.startAsync()
        } catch is CancellationError {
            finishPCMSink(trailingChunk: nil)
            if self.longSessionGenID == genID && self.isLongRecording {
                self.isLongRecording = false
                self.isLongPaused = false
                self.hotkeyManager.isLongRecordingMode = false
                self.hudPhase = .hidden
                self.hud.hide()
            }
            return
        } catch {
            finishPCMSink(trailingChunk: nil)
            if self.longSessionGenID == genID && self.isLongRecording {
                self.isLongRecording = false
                self.isLongPaused = false
                self.hotkeyManager.isLongRecordingMode = false
                self.showErrorToast(error.localizedDescription)
            }
            return
        }

        guard self.longSessionGenID == genID, self.isLongRecording else {
            audio.stop()
            finishPCMSink(trailingChunk: nil)
            return
        }

        let engineRef = engine
        let silenceTimeoutS = longSilenceTimeout.seconds
        let onUpdate: @Sendable (LongRecordingUpdate) -> Void = { [weak self] update in
            Task { @MainActor in
                guard let self, self.longSessionGenID == genID else { return }
                self.activeLongSessionRecord = update.record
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
                self.upsertLongSessionInList(update.record)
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
                let rec = await sess.currentRecord()
                self.selectedLongSessionID = rec.id
            }
        } catch is CancellationError {
            if self.longSessionGenID == genID && self.isLongRecording {
                self.longSessionStartTask = nil
                self.finishPCMSink(trailingChunk: nil)
                self.audio.stop()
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
                self.finishPCMSink(trailingChunk: nil)
                self.audio.stop()
                self.isLongRecording = false
                self.isLongPaused = false
                self.hotkeyManager.isLongRecordingMode = false
                self.clearDictationStatusText()
                self.showErrorToast("Long recording failed: \(error.localizedDescription)")
            }
        }
    }

    func toggleLongRecordingPause() async {
        guard isLongRecording, !isLongFinalizing else { return }
        if isLongPaused {
            do {
                try await audio.startAsync()
                isLongPaused = false
                hudPhase = .longRecording(isPaused: false)
                hud.reposition()
                await activeLongSession?.resume()
            } catch {
                showErrorToast("Failed to resume microphone: \(error.localizedDescription)")
            }
        } else {
            let tail = await audio.stopAndDrainTailAsync()
            if !tail.isEmpty {
                pcmSinkLock.withLock { cont in
                    _ = cont?.yield(tail)
                }
            }
            audioLevel = 0
            isLongPaused = true
            hudPhase = .longRecording(isPaused: true)
            hud.reposition()
            await activeLongSession?.pause()
        }
    }

    func stopLongRecording(autoStoppedBySilence: Bool = false) async {
        guard isLongRecording else { return }
        CrashDiagnostics.breadcrumb("stopLongRecording.start")
        let genID = longSessionGenID
        isLongRecording = false
        isLongPaused = false
        isLongFinalizing = true
        activeLongSilenceCountdownS = nil
        hotkeyManager.isLongRecordingMode = false
        audioLevel = 0
        hudPhase = .longFinalizing
        hud.reposition()

        let finalTail = await audio.stopAndDrainTailAsync()
        guard longSessionGenID == genID else { return }
        finishPCMSink(trailingChunk: finalTail)

        let sess: LongRecordingSession?
        if let ready = activeLongSession {
            activeLongSession = nil
            sess = ready
        } else if let pending = longSessionStartTask {
            longSessionStartTask = nil
            sess = try? await pending.value
        } else {
            sess = nil
        }

        guard let sess else {
            isLongFinalizing = false
            clearDictationStatusText()
            hudPhase = .hidden
            hud.hide()
            return
        }

        let saved = await sess.finish()
        guard longSessionGenID == genID else { return }

        isLongFinalizing = false
        activeLongSessionRecord = nil
        activeLongPartialText = ""
        activeLongElapsedS = 0
        activeLongSilenceCountdownS = nil
        livePreview = ""
        clearDictationStatusText()

        upsertLongSessionInList(saved)
        selectedLongSessionID = saved.id

        if soundCueEnabled {
            playReadyCue()
        }
        let toast = autoStoppedBySilence
            ? "Auto-stopped (silence) · \(saved.formattedDuration)"
            : "Transcript saved · \(saved.formattedDuration)"
        showDoneToast(toast)
        await refreshStatus()
        await refreshLongSessions()
    }

    func refreshLongSessions() async {
        let fetched = await engine.listLongSessionsAsync(limit: 100)
        longSessions = fetched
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

    func renameLongSession(id: String, title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if activeLongSessionRecord?.id == id, let live = activeLongSession {
            await live.updateTitle(trimmed)
        } else if let updated = await engine.renameLongSessionAsync(id: id, title: trimmed) {
            upsertLongSessionInList(updated)
        }
    }

    func deleteLongSession(id: String) async {
        guard activeLongSessionRecord?.id != id else { return }
        if await engine.deleteLongSessionAsync(id: id) {
            longSessions.removeAll { $0.id == id }
            if selectedLongSessionID == id {
                selectedLongSessionID = longSessions.first?.id
            }
        }
    }

    @discardableResult
    func combineLongSessions(
        ids: [String],
        title: String? = nil,
        deleteOriginals: Bool = false
    ) async -> LongRecordingRecord? {
        do {
            let combined = try await engine.combineLongSessionsAsync(
                ids: ids,
                title: title,
                deleteOriginals: deleteOriginals
            )
            await refreshLongSessions()
            selectedLongSessionID = combined.id
            showDoneToast("Combined \(ids.count) sessions · \(combined.formattedDuration)")
            return combined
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
            upsertLongSessionInList(updated)
            await refreshStatus()
        } catch {
            lastError = error.localizedDescription
            showErrorToast("Cleanup failed: \(error.localizedDescription)")
        }
    }

    func summarizeLongSession(id: String) async {
        guard longPostProcessStatusByID[id] == nil else { return }
        longPostProcessStatusByID[id] = "Preparing LLM…"
        defer { longPostProcessStatusByID.removeValue(forKey: id) }

        do {
            let updated = try await engine.summarizeLongSession(id: id) { [weak self] status in
                Task { @MainActor in
                    self?.longPostProcessStatusByID[id] = status
                }
            }
            upsertLongSessionInList(updated)
            await refreshStatus()
        } catch {
            lastError = error.localizedDescription
            showErrorToast("Summary failed: \(error.localizedDescription)")
        }
    }

    private func upsertLongSessionInList(_ record: LongRecordingRecord) {
        if let idx = longSessions.firstIndex(where: { $0.id == record.id }) {
            longSessions[idx] = record
        } else {
            longSessions.insert(record, at: 0)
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
