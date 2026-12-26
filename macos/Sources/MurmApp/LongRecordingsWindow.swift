import AppKit
import AVFoundation
import SwiftUI

/// Dedicated native macOS window for viewing live and archived Long Recording sessions,
/// timestamped transcripts, audio playback, and one-click LLM cleanup & summary.
@MainActor
final class LongRecordingsWindowController {
    private var window: NSWindow?
    private let controller: AppController

    init(controller: AppController) {
        self.controller = controller
    }

    func show() {
        if window == nil {
            let hosting = NSHostingController(
                rootView: LongRecordingsView(controller: controller)
            )
            let win = NSWindow(contentViewController: hosting)
            win.title = "Murm — Transcripts & Sessions"
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            win.setContentSize(NSSize(width: 840, height: 560))
            win.minSize = NSSize(width: 680, height: 440)
            win.isReleasedWhenClosed = false
            win.center()
            self.window = win
        }
        Task {
            await controller.refreshLongSessions()
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class LongAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var playingSessionID: String?
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0

    private var player: AVAudioPlayer?
    private var timer: Timer?

    func togglePlay(sessionID: String, audioPath: String) {
        if playingSessionID == sessionID {
            stop()
            return
        }
        stop()
        let url = URL(fileURLWithPath: audioPath)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.prepareToPlay()
            guard p.play() else { return }
            self.player = p
            self.playingSessionID = sessionID
            self.duration = p.duration
            self.currentTime = 0
            self.timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let player = self.player else { return }
                    self.currentTime = player.currentTime
                }
            }
        } catch {
            stop()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        playingSessionID = nil
        currentTime = 0
        duration = 0
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.stop()
        }
    }
}

private enum SessionDetailTab: String, CaseIterable, Identifiable {
    case transcript = "Transcript"
    case cleaned = "Cleaned"
    case summary = "Summary"
    var id: String { rawValue }
}

@MainActor
private final class LongRecordingsUIState: ObservableObject {
    @Published var activeTab: SessionDetailTab = .transcript
    @Published var titleDraft: String = ""
    @Published var pendingDeleteSession: LongRecordingRecord?
    @Published var copiedBadge: String?
    @Published var showCombineSheet: Bool = false
    @Published var combineSelectedIDs: Set<String> = []
    @Published var combineTitleDraft: String = ""
    @Published var keepOriginalsOnCombine: Bool = true
    @Published var isCombining: Bool = false
}

struct LongRecordingsView: View {
    @ObservedObject var controller: AppController
    @StateObject private var audioPlayer = LongAudioPlayer()
    @StateObject private var ui = LongRecordingsUIState()

    private var selectedSession: LongRecordingRecord? {
        if let id = controller.selectedLongSessionID,
           let match = controller.longSessions.first(where: { $0.id == id })
        {
            return match
        }
        return controller.longSessions.first
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 320)
        } detail: {
            if let session = selectedSession {
                detailView(for: session)
            } else {
                emptyDetailView
            }
        }
        .onAppear {
            Task { await controller.refreshLongSessions() }
            if let s = selectedSession {
                ui.titleDraft = s.title
            }
        }
        .onChange(of: controller.selectedLongSessionID) { _, newID in
            if let id = newID, let s = controller.longSessions.first(where: { $0.id == id }) {
                ui.titleDraft = s.title
            }
            if audioPlayer.playingSessionID != newID {
                audioPlayer.stop()
            }
        }
        .onDisappear {
            audioPlayer.stop()
        }
        .alert(
            "Delete \"\(ui.pendingDeleteSession?.title ?? "Session")\"?",
            isPresented: Binding(
                get: { ui.pendingDeleteSession != nil },
                set: { if !$0 { ui.pendingDeleteSession = nil } }
            )
        ) {
            Button("Delete", role: .destructive) {
                if let target = ui.pendingDeleteSession {
                    if audioPlayer.playingSessionID == target.id {
                        audioPlayer.stop()
                    }
                    Task { await controller.deleteLongSession(id: target.id) }
                }
                ui.pendingDeleteSession = nil
            }
            Button("Cancel", role: .cancel) {
                ui.pendingDeleteSession = nil
            }
        } message: {
            Text("This permanently removes the local audio file and Markdown transcript from ~/.murm/transcripts/.")
        }
        .sheet(isPresented: $ui.showCombineSheet) {
            combineSessionsSheet
        }
    }

    // MARK: - Sidebar

    private var finishedSessions: [LongRecordingRecord] {
        controller.longSessions.filter { !$0.isLive }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                if controller.isLongRecording {
                    Button {
                        Task { await controller.stopLongRecording() }
                    } label: {
                        Label(
                            "Stop · \(TranscriptSegment.formatTimestamp(controller.activeLongElapsedS))",
                            systemImage: "stop.circle.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.regular)
                } else {
                    Button {
                        Task { await controller.beginLongRecording() }
                    } label: {
                        Label("New Recording", systemImage: "record.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(controller.isDictating)
                }

                Button {
                    openCombineSheet()
                } label: {
                    Label("Combine Sessions…", systemImage: "arrow.triangle.merge")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
                .disabled(finishedSessions.count < 2)
                .help("Merge multiple sessions in chronological order")
            }
            .padding(10)

            Divider()

            if controller.longSessions.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "waveform.and.mic")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)
                    Text("No sessions yet")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("Double-tap your hotkey or click New Recording to start.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                    Spacer()
                }
            } else {
                List(selection: $controller.selectedLongSessionID) {
                    ForEach(controller.longSessions) { session in
                        sidebarRow(session)
                            .tag(session.id)
                            .contextMenu {
                                Button("Copy Markdown") {
                                    copyWithFeedback(session.renderMarkdown(), badge: "Copied MD")
                                }
                                Button("Reveal in Finder") {
                                    revealInFinder(path: session.markdownPath)
                                }
                                if !session.isLive {
                                    Divider()
                                    Button("Delete…", role: .destructive) {
                                        ui.pendingDeleteSession = session
                                    }
                                }
                            }
                    }
                }
                .listStyle(.sidebar)
            }
        }
    }

    private func sidebarRow(_ session: LongRecordingRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor(session.status))
                    .frame(width: 7, height: 7)
                Text(session.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(session.isLive && controller.activeLongSessionRecord?.id == session.id
                    ? TranscriptSegment.formatTimestamp(controller.activeLongElapsedS)
                    : session.formattedDuration)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Text(session.createdDate.formatted(date: .abbreviated, time: .shortened))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 2)
                if let clean = session.cleanText, !clean.isEmpty {
                    pillBadge("Clean", color: .cyan)
                }
                if let sum = session.summaryText, !sum.isEmpty {
                    pillBadge("Summary", color: .purple)
                }
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: - Detail Pane

    private func detailView(for session: LongRecordingRecord) -> some View {
        let isLiveSession = controller.activeLongSessionRecord?.id == session.id
            && (controller.isLongRecording || controller.isLongFinalizing)
        let postStatus = controller.longPostProcessStatusByID[session.id]
        let hasText = !session.rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 0) {
            // Header
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField("Session title", text: $ui.titleDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 17, weight: .bold))
                        .onSubmit {
                            Task { await controller.renameLongSession(id: session.id, title: ui.titleDraft) }
                        }

                    Spacer()

                    if let badge = ui.copiedBadge {
                        Label(badge, systemImage: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.green)
                    }

                    if !isLiveSession && FileManager.default.fileExists(atPath: session.audioPath) {
                        let isPlaying = audioPlayer.playingSessionID == session.id
                        Button {
                            audioPlayer.togglePlay(sessionID: session.id, audioPath: session.audioPath)
                        } label: {
                            Label(
                                isPlaying
                                    ? "\(TranscriptSegment.formatTimestamp(audioPlayer.currentTime)) / \(TranscriptSegment.formatTimestamp(audioPlayer.duration))"
                                    : "Play",
                                systemImage: isPlaying ? "stop.fill" : "play.fill"
                            )
                        }
                        .controlSize(.small)
                    }

                    Button {
                        revealInFinder(path: session.markdownPath)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .controlSize(.small)
                    .help("Reveal audio.wav & transcript.md in Finder")

                    Button {
                        copyWithFeedback(session.renderMarkdown(), badge: "Copied Markdown")
                    } label: {
                        Label("Copy MD", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)

                    if !isLiveSession {
                        Button(role: .destructive) {
                            ui.pendingDeleteSession = session
                        } label: {
                            Image(systemName: "trash")
                        }
                        .controlSize(.small)
                        .help("Delete session")
                    }
                }

                HStack(spacing: 10) {
                    Label(session.createdDate.formatted(date: .abbreviated, time: .standard), systemImage: "calendar")
                    Text("·")
                    Label(
                        isLiveSession
                            ? TranscriptSegment.formatTimestamp(controller.activeLongElapsedS)
                            : session.formattedDuration,
                        systemImage: "clock"
                    )
                    Text("·")
                    Text("\(session.segments.count) segment\(session.segments.count == 1 ? "" : "s")")
                    if let llm = session.llmModel, !llm.isEmpty {
                        Text("·")
                        Text("LLM: \(llm)")
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(session.status.capitalized)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(statusColor(session.status))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(statusColor(session.status).opacity(0.14), in: Capsule())
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            // Live Recording Banner
            if isLiveSession {
                HStack(spacing: 10) {
                    Circle()
                        .fill(controller.isLongPaused ? Color.orange : Color.red)
                        .frame(width: 9, height: 9)
                    WaveformBars(
                        level: controller.isLongPaused ? 0 : controller.audioLevel,
                        tint: controller.isLongPaused ? .orange : .red
                    )
                    .frame(width: 44, height: 16)
                    Text(controller.isLongPaused ? "Recording paused" : "Recording & saving continuously to disk…")
                        .font(.system(size: 12, weight: .medium))
                    if let countdown = controller.activeLongSilenceCountdownS, !controller.isLongPaused {
                        Text("· Auto-stopping in \(countdown)s (silence)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    } else if let status = controller.warmupStatusText, !status.isEmpty {
                        Text("· \(status)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.cyan)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        Task { await controller.toggleLongRecordingPause() }
                    } label: {
                        Label(
                            controller.isLongPaused ? "Resume" : "Pause",
                            systemImage: controller.isLongPaused ? "play.fill" : "pause.fill"
                        )
                    }
                    .controlSize(.small)
                    .disabled(controller.isTogglingLongPause || controller.isLongFinalizing)
                    Button {
                        Task { await controller.stopLongRecording() }
                    } label: {
                        Label("Stop & Save", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background((controller.isLongPaused ? Color.orange : Color.red).opacity(0.10))
            }

            Divider()

            // Tabs & LLM Post-Processing Bar
            HStack(spacing: 10) {
                Picker("", selection: $ui.activeTab) {
                    ForEach(SessionDetailTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 260)

                Spacer()

                if let progress = postStatus {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(progress)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                } else if !isLiveSession && hasText {
                    Button {
                        Task {
                            await controller.cleanupLongSession(id: session.id)
                            ui.activeTab = .cleaned
                        }
                    } label: {
                        Label(
                            (session.cleanText?.isEmpty == false) ? "Re-clean" : "Clean with LLM",
                            systemImage: "sparkles"
                        )
                    }
                    .controlSize(.small)

                    Button {
                        Task {
                            await controller.summarizeLongSession(id: session.id)
                            ui.activeTab = .summary
                        }
                    } label: {
                        Label(
                            (session.summaryText?.isEmpty == false) ? "Re-summarize" : "Summarize",
                            systemImage: "list.bullet.rectangle"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            // Tab Content
            switch ui.activeTab {
            case .transcript:
                transcriptTab(for: session, isLiveSession: isLiveSession)
            case .cleaned:
                cleanedTab(for: session, isLiveSession: isLiveSession, isRunning: postStatus != nil)
            case .summary:
                summaryTab(for: session, isLiveSession: isLiveSession, isRunning: postStatus != nil)
            }
        }
    }

    private func transcriptTab(for session: LongRecordingRecord, isLiveSession: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if session.segments.isEmpty && (!isLiveSession || controller.activeLongPartialText.isEmpty) {
                            Text(isLiveSession ? "Listening… speak naturally and finalized segments will appear here every ~25 seconds." : "No speech was transcribed in this session.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .padding(.top, 20)
                        } else {
                            ForEach(session.segments) { seg in
                                HStack(alignment: .top, spacing: 10) {
                                    Text(seg.timestampRangeLabel)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 96, alignment: .leading)
                                        .padding(.top, 2)
                                    Text(seg.text)
                                        .font(.system(size: 13))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(10)
                                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                                .id("seg-\(seg.id)")
                            }

                            if isLiveSession && !controller.activeLongPartialText.isEmpty {
                                HStack(alignment: .top, spacing: 10) {
                                    Text("LIVE")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.red)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.red.opacity(0.14), in: Capsule())
                                        .frame(width: 96, alignment: .leading)
                                    Text(controller.activeLongPartialText)
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(10)
                                .background(Color.red.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                                .id("live-partial")
                            }
                        }
                    }
                    .padding(16)
                }
                .onChange(of: session.segments.count) { _, _ in
                    if isLiveSession, let last = session.segments.last {
                        withAnimation { proxy.scrollTo("seg-\(last.id)", anchor: .bottom) }
                    }
                }
                .onChange(of: controller.activeLongPartialText) { _, newVal in
                    if isLiveSession && !newVal.isEmpty {
                        proxy.scrollTo("live-partial", anchor: .bottom)
                    }
                }
            }

            if !session.rawText.isEmpty {
                Divider()
                HStack {
                    Text(session.markdownPath)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        copyWithFeedback(session.rawText, badge: "Copied Transcript")
                    } label: {
                        Label("Copy Transcript", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }
        }
    }

    private func cleanedTab(for session: LongRecordingRecord, isLiveSession: Bool, isRunning: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let clean = session.cleanText?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty {
                ScrollView {
                    Text(clean)
                        .font(.system(size: 13.5))
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18)
                }
                Divider()
                HStack {
                    Spacer()
                    Button {
                        copyWithFeedback(clean, badge: "Copied Cleaned")
                    } label: {
                        Label("Copy Cleaned", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            } else {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "sparkles")
                        .font(.system(size: 28))
                        .foregroundStyle(.cyan.opacity(0.75))
                    Text("No cleaned transcript yet")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("Run chunked LLM cleanup to remove filler words, fix punctuation, and apply your Personal Dictionary & Snippets.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                    if !isLiveSession && !session.rawText.isEmpty {
                        Button {
                            Task { await controller.cleanupLongSession(id: session.id) }
                        } label: {
                            Label("Clean with LLM", systemImage: "sparkles")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isRunning)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func summaryTab(for session: LongRecordingRecord, isLiveSession: Bool, isRunning: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let summary = session.summaryText?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                ScrollView {
                    Text(LocalizedStringKey(summary))
                        .font(.system(size: 13.5))
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18)
                }
                Divider()
                HStack {
                    Spacer()
                    Button {
                        copyWithFeedback(summary, badge: "Copied Summary")
                    } label: {
                        Label("Copy Summary", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            } else {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 28))
                        .foregroundStyle(.purple.opacity(0.8))
                    Text("No summary generated yet")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("Generate an overview, key points, and action items locally using your configured LLM (automatically chunked for long recordings).")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                    if !isLiveSession && !session.rawText.isEmpty {
                        Button {
                            Task { await controller.summarizeLongSession(id: session.id) }
                        } label: {
                            Label("Generate Summary", systemImage: "list.bullet.rectangle")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isRunning)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var emptyDetailView: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.and.mic")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("Long Recording & Transcripts")
                .font(.system(size: 16, weight: .semibold))
            Text("Double-tap your dictation hotkey anywhere to start recording continuously to disk.\nTap the hotkey once more when finished — audio and Markdown are saved to ~/.murm/transcripts/.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button {
                Task { await controller.beginLongRecording() }
            } label: {
                Label("Start Long Recording", systemImage: "record.circle")
            }
            .buttonStyle(.borderedProminent)
            .disabled(controller.isDictating)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Combine Sessions Sheet

    private func openCombineSheet() {
        let candidates = finishedSessions
        let today = Calendar.current
        let todayIDs = candidates
            .filter { today.isDateInToday($0.createdDate) }
            .map(\.id)
        if todayIDs.count >= 2 {
            ui.combineSelectedIDs = Set(todayIDs)
        } else {
            ui.combineSelectedIDs = Set(candidates.prefix(2).map(\.id))
        }
        ui.combineTitleDraft = ""
        ui.keepOriginalsOnCombine = true
        ui.isCombining = false
        ui.showCombineSheet = true
    }

    private var chronologicalSelectedForCombine: [LongRecordingRecord] {
        finishedSessions
            .filter { ui.combineSelectedIDs.contains($0.id) }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id < rhs.id
            }
    }

    private var combineSessionsSheet: some View {
        let candidates = finishedSessions
        let ordered = chronologicalSelectedForCombine
        let totalDur = ordered.reduce(0.0) { $0 + $1.durationS }
        let totalSegs = ordered.reduce(0) { $0 + max($1.segments.count, $1.rawText.isEmpty ? 0 : 1) }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Combine Sessions")
                        .font(.system(size: 16, weight: .bold))
                    Text("Selected sessions are automatically merged in chronological order (audio + timestamped transcript).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Button("Select Today") {
                    let cal = Calendar.current
                    ui.combineSelectedIDs = Set(candidates.filter { cal.isDateInToday($0.createdDate) }.map(\.id))
                }
                .controlSize(.small)

                Button("Select All") {
                    ui.combineSelectedIDs = Set(candidates.map(\.id))
                }
                .controlSize(.small)

                Button("Clear") {
                    ui.combineSelectedIDs.removeAll()
                }
                .controlSize(.small)
                .disabled(ui.combineSelectedIDs.isEmpty)

                Spacer()

                Text("\(ordered.count) selected · \(TranscriptSegment.formatTimestamp(totalDur)) · \(totalSegs) segs")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            List {
                ForEach(candidates) { session in
                    let isSelected = ui.combineSelectedIDs.contains(session.id)
                    Button {
                        if isSelected {
                            ui.combineSelectedIDs.remove(session.id)
                        } else {
                            ui.combineSelectedIDs.insert(session.id)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 14))
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(session.title)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(session.createdDate.formatted(date: .abbreviated, time: .standard))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(session.formattedDuration)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.quaternary, lineWidth: 1)
            )
            .frame(minHeight: 200)

            if ordered.count >= 2 {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Merge order (oldest → newest):")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(ordered.map { "\($0.title) (\($0.formattedDuration))" }.joined(separator: "  →  "))
                        .font(.system(size: 11))
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(2)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack(spacing: 10) {
                Text("Title")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField("Auto-generated title (optional)", text: $ui.combineTitleDraft)
                    .textFieldStyle(.roundedBorder)
            }

            Toggle("Keep original sessions", isOn: $ui.keepOriginalsOnCombine)
                .font(.system(size: 12))

            HStack {
                if ui.isCombining {
                    ProgressView().controlSize(.small)
                    Text("Combining audio & transcript…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") {
                    ui.showCombineSheet = false
                }
                .disabled(ui.isCombining)

                Button("Combine \(ordered.count) Sessions") {
                    let ids = ordered.map(\.id)
                    let customTitle = ui.combineTitleDraft
                    let deleteOrig = !ui.keepOriginalsOnCombine
                    ui.isCombining = true
                    Task {
                        let result = await controller.combineLongSessions(
                            ids: ids,
                            title: customTitle,
                            deleteOriginals: deleteOrig
                        )
                        ui.isCombining = false
                        if let result {
                            ui.titleDraft = result.title
                            ui.activeTab = .transcript
                            ui.showCombineSheet = false
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(ordered.count < 2 || ui.isCombining)
            }
        }
        .padding(18)
        .frame(width: 520, height: 470)
    }

    // MARK: - Helpers

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "recording": return .red
        case "paused": return .orange
        case "completed": return .green
        case "interrupted": return .yellow
        case "failed": return .red
        default: return .secondary
        }
    }

    private func pillBadge(_ label: String, color: Color) -> some View {
        Text(label)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    private func copyWithFeedback(_ text: String, badge: String) {
        controller.copyTextToClipboard(text, label: badge)
        ui.copiedBadge = badge
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            if ui.copiedBadge == badge {
                ui.copiedBadge = nil
            }
        }
    }
}
