# Task 01: Automated Mistake Notebook & Regression Eval (Zero Manual Input)

- **Status**: `todo`
- **Priority**: Medium
- **Scope**: Passive local audio/context capture in `Sotto.app` + offline LLM-as-a-Judge / Audio Teacher mistake screening + automated replay benchmark scripts.

## Goal

Automatically capture real-world dictation failures **without requiring manual user input or manual labeling**, attributing issues cleanly to Stage-1 (ASR) vs. Stage-2 (LLM), so every model upgrade or prompt change can be evaluated quantitatively against real daily usage.

## Background & Context

- `SottoStore` (`~/.sotto/sotto.db`) currently records `raw_text`, `clean_text`, `mode`, `duration_s`, `timings_json`, `asr_model`, and `llm_model`, but does **not** retain the raw audio WAV or frontmost app `context`.
- Without saved WAV audio, Stage-1 ASR iterations (e.g., 4-bit → 8-bit) cannot be replayed on historical failures.
- Without an automated judge, users will not reliably label mistakes by hand every day.

## Implementation Checklist

### 1. Passive Local Capture (`Sotto.app` / `NativeEngine`)
- [ ] Add config options in `macos/Sources/SottoApp/Runtime/SottoConfig.swift`:
  - `save_recent_audio` (Bool, default `true`)
  - `recent_audio_retention_days` (Int, default `7`)
  - `recent_audio_max_files` (Int, default `300`)
- [ ] Persist 16 kHz mono WAV per dictation to `~/.sotto/recordings/YYYY-MM-DD/<history_id>.wav` in `NativeDictationSession.commit()` (`macos/Sources/SottoApp/Runtime/NativeEngine.swift`) and prune old files according to retention settings.
- [ ] Extend `history` table schema in `macos/Sources/SottoApp/Runtime/SottoStore.swift` (backward-compatible `ALTER TABLE` migration for existing `~/.sotto/sotto.db`):
  - `context TEXT DEFAULT ''`
  - `style TEXT DEFAULT 'default'`
  - `audio_path TEXT`
  - `dictionary_json TEXT DEFAULT '[]'`
- [ ] Add zero-input implicit failure signals:
  - Flag previous history item as `suspected_retry` if a new dictation occurs within 10–15s with similar phrasing/length.
  - Optional: flag `suspected_undo` if `⌘Z` is detected within ~3s of paste.

### 2. Offline Automated Judge & Attribution (`bench/judge_mistakes.py`)
- [ ] Build a CLI script that scans recent `history` entries from `~/.sotto/sotto.db` (e.g., `--since 24h` or `--date YYYY-MM-DD`) using a stronger judge model API (configurable via OpenAI-compatible or Gemini API env vars — never self-judging with the local 4B model).
- [ ] **Stage-1 Attribution (`Audio → raw_text`)**:
  - Text screening on `raw_text + context` to flag awkward/nonsensical output, phonetic misrecognitions (e.g., `Voxt → VoltaX`, `LLM → LNM`, `Qwen → 前文`, `feature → 飞车`), unexpected translation, empty output, or repetition loops.
  - **Audio Teacher Re-Transcription**: For flagged or `suspected_retry` items with saved `.wav`, send the `.wav` to a stronger multimodal/ASR teacher model, diff against local `raw_text` to confirm Stage-1 attribution, and synthesize a `silver_expected` transcript.
- [ ] **Stage-2 Attribution (`raw_text → clean_text`)**:
  - Evaluate `(raw_text, clean_text, style, context, dictionary)` for:
    1. Swallowed / dropped clauses
    2. Unwanted translation or altered ZH/EN code-switching ratio
    3. Answering/continuing instead of cleaning
    4. Leaked `<context>` / XML tags, or unremoved fillers / self-corrections
    5. Ignored personal dictionary terms
- [ ] Archive confirmed/flagged cases into `~/.sotto/mistakes.jsonl` and copy their `.wav` files into `~/.sotto/mistakes/audio/` so they survive rolling cleanup.
- [ ] Print/write a concise daily summary (and surface recurring misheard proper nouns as dictionary candidates).

### 3. Automated Regression Replay (`bench/eval_mistakes.py`)
- [ ] Support three replay modes against `~/.sotto/mistakes.jsonl`:
  - `--mode asr`: Replay archived `.wav` files against a candidate `qwen3_asr_server` + model repo; report CER/WER, proper-noun hit rate, and latency.
  - `--mode llm`: Replay `(raw_text, context, style, dictionary)` against a candidate `llama-server` model / prompt; report pass rate, fixed vs. regressed count, TTFT, `cache_n`, and E2E latency.
  - `--mode e2e`: Replay `.wav → candidate ASR → candidate LLM → automated Judge`, outputting a Markdown A/B comparison table.

## Acceptance Criteria

- [ ] Existing `~/.sotto/sotto.db` migrates cleanly without losing history, dictionary, or snippets.
- [ ] `cd macos && swift build` passes with zero errors or warnings.
- [ ] Dictations write rolling WAV files locally and respect `save_recent_audio = false`.
- [ ] Running `bench/judge_mistakes.py` on sample history rows classifies Stage-1 vs. Stage-2 errors and writes valid `~/.sotto/mistakes.jsonl` + archived WAVs.
- [ ] Running `bench/eval_mistakes.py` produces a reproducible Markdown diff report for ASR-only, LLM-only, and E2E modes.
