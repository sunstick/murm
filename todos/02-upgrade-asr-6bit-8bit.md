# Task 02: Upgrade Stage-1 ASR Model to 8-bit or 6-bit

- **Status**: `evaluated · keep 4bit`
- **Priority**: Medium
- **Scope**: Benchmark `Qwen3-ASR-1.7B-8bit` and `Qwen3-ASR-1.7B-6bit` against the current `4bit` default on Apple Silicon (16 GB unified memory), then promote the winner as the new default if accuracy improves within latency/RAM budgets.

## Progress

See the [native benchmark](../bench/results/native-2026-12-12.md). All three quantizations ran. None improved glossary hits, and both larger models increased release latency and footprint. Keep the default and support all three menu labels.

## Goal

Reduce phonetic and bilingual code-switching recognition errors (e.g., proper nouns, technical English terms embedded in Chinese speech) by upgrading the default Stage-1 ASR quantization from `4bit` to `8bit` or `6bit` if benchmarks confirm a clear win.

## Background & Context

- Current default in `macos/Sources/SottoApp/Runtime/SottoConfig.swift`:
  - `asrModelRepo = "mlx-community/Qwen3-ASR-1.7B-4bit"`
- Comparable native MLX apps (e.g., VoxtMini on the same `sglang_omni_mlx` `qwen3_asr_server`) default to `Qwen3-ASR-1.7B-8bit` (with `6bit` as an option and `0.6B-4bit` for low-RAM machines).
- Target baseline hardware: 16 GB Apple Silicon Mac running macOS + foreground apps + Stage-1 ASR + Stage-2 4B LLM (~2.5–3.5 GB).

## Implementation Checklist

- [x] Verify Hugging Face MLX repos available for `Qwen3-ASR-1.7B-8bit` and `Qwen3-ASR-1.7B-6bit` (e.g., under `mlx-community/`) and confirm compatibility with the bundled `.runtime/bin/qwen3_asr_server`.
- [x] Run A/B benchmarks using `bash bench/run.sh asr` (plus additional bilingual ZH/EN technical speech clips if needed) comparing:
  - `mlx-community/Qwen3-ASR-1.7B-4bit` (baseline)
  - `mlx-community/Qwen3-ASR-1.7B-6bit`
  - `mlx-community/Qwen3-ASR-1.7B-8bit`
- [x] Measure and record in a short report under `bench/results/`:
  - Bilingual ZH/EN CER/WER and proper-noun accuracy
  - Streaming preview latency & release finalize latency (`asr_release_ms`, both short full-decode <=5s and longer `realtime_session` reuse)
  - Cold startup time & unified memory footprint (`footprint_mb` / `rss_mb`)
  - English hotword guard behavior (`Prompts.buildASRHotwordPrompt` 1.7B rule)
- [x] Evaluate the default and change it only for a clear win. Review these files.
  - `macos/Sources/SottoApp/Runtime/SottoConfig.swift` (`asrModelRepo`)
  - `macos/Sources/SottoApp/MenuBarView.swift` (`cleanModelName` suffix trimming for `-8bit` / `-6bit`)

## Acceptance Criteria

- [x] Side-by-side benchmark table saved in `bench/results/` covering accuracy, latency, and RAM footprint for 4-bit vs. 6-bit vs. 8-bit.
- [ ] Combined memory footprint (App + ASR + Stage-2 LLM) stays comfortable on a 16 GB Mac without swap thrashing.
- [ ] `cd macos && swift build` passes cleanly, and end-to-end smoke test with `qwen3_asr_server` succeeds.
