import Foundation

/// Outcome returned by `AppController.renameLongSession(id:title:)`.
enum LongSessionRenameOutcome: Sendable, Equatable {
    case renamed(LongRecordingRecord)
    case unchanged(LongRecordingRecord)
    case failed(String)
}

/// Pure, AppKit-free coordinator for the Long Recording session list, monotonic live updates,
/// refresh invalidation tokens, independent field merges, and cross-operation mutual exclusion.
struct LongSessionListState: Sendable {
    var sessions: [LongRecordingRecord] = []
    var activeLiveRecord: LongRecordingRecord? = nil
    var liveGenID: UInt64 = 0
    var lastAppliedLiveRevision: UInt64 = 0
    var refreshToken: UInt64 = 0
    var renamingIDs: Set<String> = []
    var deletingIDs: Set<String> = []
    var combiningIDs: Set<String> = []

    @discardableResult
    mutating func advanceLiveGeneration() -> UInt64 {
        liveGenID &+= 1
        lastAppliedLiveRevision = 0
        activeLiveRecord = nil
        return liveGenID
    }

    mutating func markAuthoritativeMutation() {
        refreshToken &+= 1
    }

    mutating func beginRefresh() -> UInt64 {
        refreshToken &+= 1
        return refreshToken
    }

    @discardableResult
    mutating func applyRefresh(token: UInt64, fetched: [LongRecordingRecord]) -> Bool {
        guard token == refreshToken else { return false }
        sessions = fetched
        // Preserve authoritative in-memory live state (duration/segments/title) even if the
        // fetched disk snapshot lagged behind or a live snapshot write failed.
        if let live = activeLiveRecord {
            upsertRaw(live)
        }
        return true
    }

    /// Synchronously removes deleted originals, upserts the newly combined session, and
    /// invalidates any in-flight refresh token so later dropped refreshes cannot hide the result.
    mutating func applyCombine(combined: LongRecordingRecord, deletedOriginalIDs: [String]) {
        if !deletedOriginalIDs.isEmpty {
            let deletedSet = Set(deletedOriginalIDs)
            sessions.removeAll { deletedSet.contains($0.id) }
        }
        upsertRaw(combined)
        markAuthoritativeMutation()
    }

    @discardableResult
    mutating func applyLiveUpdate(genID: UInt64, revision: UInt64, record: LongRecordingRecord) -> Bool {
        guard genID == liveGenID, revision >= lastAppliedLiveRevision else { return false }
        lastAppliedLiveRevision = revision
        activeLiveRecord = record
        refreshToken &+= 1
        upsertRaw(record)
        return true
    }

    mutating func upsert(_ record: LongRecordingRecord) {
        refreshToken &+= 1
        upsertRaw(record)
    }

    /// Merges ONLY rename fields (`title`, monotonic `updatedAt`) onto an existing row.
    /// Returns `nil` if the session was concurrently deleted (never resurrects deleted rows).
    @discardableResult
    mutating func mergeExistingRename(_ updated: LongRecordingRecord) -> LongRecordingRecord? {
        guard let idx = sessions.firstIndex(where: { $0.id == updated.id }) else { return nil }
        sessions[idx].title = updated.title
        sessions[idx].updatedAt = max(sessions[idx].updatedAt, updated.updatedAt)
        refreshToken &+= 1
        return sessions[idx]
    }

    /// Merges ONLY post-process fields (`cleanText`, `llmModel`, monotonic `updatedAt`) onto an
    /// existing row, preserving any newer `title` written concurrently by rename.
    /// Returns `nil` if the session was concurrently deleted (never resurrects deleted rows).
    @discardableResult
    mutating func mergeExistingPostProcess(_ updated: LongRecordingRecord) -> LongRecordingRecord? {
        guard let idx = sessions.firstIndex(where: { $0.id == updated.id }) else { return nil }
        sessions[idx].cleanText = updated.cleanText
        sessions[idx].llmModel = updated.llmModel
        sessions[idx].updatedAt = max(sessions[idx].updatedAt, updated.updatedAt)
        refreshToken &+= 1
        return sessions[idx]
    }

    mutating func removeSession(id: String) {
        sessions.removeAll { $0.id == id }
        refreshToken &+= 1
    }

    func canStartRename(id: String) -> Bool {
        !renamingIDs.contains(id) && !deletingIDs.contains(id) && !combiningIDs.contains(id)
    }

    func canStartDelete(id: String) -> Bool {
        !renamingIDs.contains(id) && !deletingIDs.contains(id) && !combiningIDs.contains(id)
    }

    func canStartCombine(ids: [String]) -> Bool {
        !ids.contains { deletingIDs.contains($0) || combiningIDs.contains($0) || renamingIDs.contains($0) }
    }

    private mutating func upsertRaw(_ record: LongRecordingRecord) {
        if let idx = sessions.firstIndex(where: { $0.id == record.id }) {
            sessions[idx] = record
        } else {
            sessions.insert(record, at: 0)
        }
    }
}

/// Pure, AppKit-free state machine coordinating inline title editing and the Rename sheet
/// so at most one rename surface is active and double-submissions are prevented synchronously.
struct LongRenameEditorState: Sendable, Equatable {
    enum SubmitPreparation: Equatable {
        case blocked
        case empty
        case noOp(sessionID: String)
        case proceed(sessionID: String, draft: String, token: UInt64)
    }

    enum SubmitCompletion: Equatable {
        case ignored
        case completedChanged(sessionID: String)
        case completedUnchanged(sessionID: String)
        case failed(String)
    }

    var inlineSessionID: String? = nil
    var inlineDraft: String = ""
    var inlineError: String? = nil
    var sheetSession: LongRecordingRecord? = nil
    var sheetDraft: String = ""
    var sheetError: String? = nil
    var isSubmitting: Bool = false
    var requestToken: UInt64 = 0
    var activeTargetID: String? = nil

    @discardableResult
    mutating func beginInlineEdit(session: LongRecordingRecord) -> Bool {
        guard !isSubmitting, sheetSession == nil else { return false }
        inlineSessionID = session.id
        inlineDraft = session.title
        inlineError = nil
        return true
    }

    mutating func cancelInlineEdit() {
        guard !isSubmitting else { return }
        clearInlineState()
    }

    @discardableResult
    mutating func openSheet(session: LongRecordingRecord) -> Bool {
        guard !isSubmitting else { return false }
        clearInlineState()
        sheetSession = session
        sheetDraft = session.title
        sheetError = nil
        return true
    }

    mutating func dismissSheet() {
        guard !isSubmitting else { return }
        clearSheetState()
    }

    mutating func prepareInlineSubmit(currentTitle: String) -> SubmitPreparation {
        guard !isSubmitting, let id = inlineSessionID else { return .blocked }
        if inlineDraft == currentTitle {
            clearInlineState()
            return .noOp(sessionID: id)
        }
        guard let normalized = LongRecordingRecord.normalizedTitle(inlineDraft) else {
            inlineError = "Title cannot be empty"
            return .empty
        }
        if normalized == currentTitle {
            clearInlineState()
            return .noOp(sessionID: id)
        }
        isSubmitting = true
        inlineError = nil
        requestToken &+= 1
        activeTargetID = id
        return .proceed(sessionID: id, draft: inlineDraft, token: requestToken)
    }

    mutating func prepareSheetSubmit() -> SubmitPreparation {
        guard !isSubmitting, let target = sheetSession else { return .blocked }
        if sheetDraft == target.title {
            clearSheetState()
            return .noOp(sessionID: target.id)
        }
        guard let normalized = LongRecordingRecord.normalizedTitle(sheetDraft) else {
            sheetError = "Title cannot be empty"
            return .empty
        }
        if normalized == target.title {
            clearSheetState()
            return .noOp(sessionID: target.id)
        }
        isSubmitting = true
        sheetError = nil
        requestToken &+= 1
        activeTargetID = target.id
        return .proceed(sessionID: target.id, draft: sheetDraft, token: requestToken)
    }

    @discardableResult
    mutating func finishSubmit(token: UInt64, outcome: LongSessionRenameOutcome) -> SubmitCompletion {
        guard token == requestToken else { return .ignored }
        isSubmitting = false
        activeTargetID = nil
        switch outcome {
        case .renamed(let rec):
            clearInlineState()
            clearSheetState()
            return .completedChanged(sessionID: rec.id)
        case .unchanged(let rec):
            clearInlineState()
            clearSheetState()
            return .completedUnchanged(sessionID: rec.id)
        case .failed(let msg):
            if sheetSession != nil {
                sheetError = msg
            } else if inlineSessionID != nil {
                inlineError = msg
            }
            return .failed(msg)
        }
    }

    mutating func handleDisplayedSessionChange(newSessionID: String?) {
        guard !isSubmitting else { return }
        if let activeInline = inlineSessionID, activeInline != newSessionID {
            clearInlineState()
        }
    }

    private mutating func clearInlineState() {
        inlineSessionID = nil
        inlineDraft = ""
        inlineError = nil
    }

    private mutating func clearSheetState() {
        sheetSession = nil
        sheetDraft = ""
        sheetError = nil
    }
}
