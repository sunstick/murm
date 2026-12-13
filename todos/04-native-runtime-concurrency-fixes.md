# Task 04: Fix Post-`v0.4.0` Native Runtime Concurrency Edge Cases

- **Status**: `implemented · partial verification`
- **Priority**: High
- **Scope**: Three targeted concurrency/cancellation fixes identified during the post-`v0.4.0` verification code review.

## Progress

Implemented in `387a8a7`. The [loopback test](../tests/test_download_cancel.py) verifies both shared and last-waiter cancellation. Debug and release builds pass. Manual Esc and application lifecycle checks remain open.

## Goal

Eliminate three remaining cancellation and session-lifecycle race conditions in the native Swift runtime without changing public behavior or UI.

## Implementation Checklist

### 1. Propagate Cancellation Through `HFModelStore` Deduplicated Tasks (Medium-High)
- **File**: `macos/Sources/SottoApp/Runtime/HFModelStore.swift` (lines 30–45, 113–128)
- **Problem**: `resolveModelDirectory` and `resolveGGUFFile` create unstructured `Task` instances stored in `inFlightDirs` / `inFlightGGUFs` and `await task.value`. Cancelling a caller (e.g., `NativeASRSupervisor.stop()` or `NativeLLMService.stop()` cancelling `startTask`) does **not** cancel the unstructured task or wake `await task.value`. Consequently, `FastFileDownloader`'s `withTaskCancellationHandler` never fires, and `stop()` blocks until a multi-GB download completes.
- **Fix**:
  - Track active waiter count (or waiter IDs) per in-flight key.
  - Wrap each caller's wait in `withTaskCancellationHandler` so a cancelled caller immediately receives `CancellationError`.
  - When the last remaining waiter for a key cancels, cancel the underlying download `Task` (triggering `FastFileDownloader.cancelActiveDownload()`) and remove the key from the map.

### 2. Guard Stale Session Cleanup in `AppController.commitDictation()` (Medium)
- **File**: `macos/Sources/SottoApp/AppController.swift` (lines 482–485, 497–501, 540–573)
- **Problem**: After `await commitTask.value` resolves or throws, `activeCommitTask = nil`, `activeSession = nil`, and `isFinalizing = false` execute **before** `guard dictationSessionID == sessionID`. Likewise, lines 483 and 499 set `isFinalizing = false` inside the `dictationSessionID != sessionID` branch. If the user cancels Dictation #1 with `Esc` and immediately starts/commits Dictation #2, Dictation #1's unwinding task can clobber Dictation #2's active state.
- **Fix**:
  - Only mutate `activeCommitTask`, `activeSession`, `sessionStartTask`, and `isFinalizing` when `dictationSessionID == sessionID`.
  - When `dictationSessionID != sessionID`, only perform local cleanup on the stale session object (e.g., `await started.cancel()`) and return immediately without touching `AppController`'s shared state.

### 3. Abort `ws.receive()` Immediately on Cancellation During ASR Handshake (Low)
- **File**: `macos/Sources/SottoApp/Runtime/NativeASRSupervisor.swift` (lines 343–383)
- **Problem**: `receiveSessionUpdated` cancels the WebSocket on timeout, but if the enclosing Task is cancelled externally while `ws.receive()` is suspended, `ws.cancel` is not called immediately, which can delay cancellation until the 15s timeout fires.
- **Fix**:
  - Wrap `receiveSessionUpdated` in `withTaskCancellationHandler` calling `ws.cancel(with: .goingAway, reason: nil)` on cancel.

## Acceptance Criteria

- [x] `cd macos && swift build` (and `swift build -c release`) compiles with zero errors and zero Swift warnings.
- [x] Cancelling a download task mid-transfer aborts `URLSessionDownloadTask` immediately (within <200ms) instead of waiting for completion, while a second concurrent waiter keeps the download alive if only the first waiter cancels.
- [ ] Rapidly pressing `Esc` during finalizing and immediately starting a new dictation never leaves `isFinalizing` or `activeSession` corrupted.
- [ ] No regressions in normal cold-start, warm dictation, `Unload`, or app quit flows.
