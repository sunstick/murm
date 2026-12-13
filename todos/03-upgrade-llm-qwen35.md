# Task 03: Upgrade Stage-2 LLM to Qwen 3.5

- **Status**: `evaluated · keep Qwen3`
- **Priority**: Medium
- **Scope**: Benchmark `Qwen3.5` GGUF models under the bundled native `llama-server` against the current `Qwen3-4B-Instruct-2507-Q4_K_M` default, adapt prompts/flags if needed, and switch the default if quality and latency are validated.

## Progress

See the [native benchmark](../bench/results/native-2026-12-12.md). All three models ran on build 13171. Promotion requires a clear overall win.

## Goal

Evaluate and upgrade Sotto's default Stage-2 local cleanup/rewrite LLM from `unsloth/Qwen3-4B-Instruct-2507-GGUF` (`Qwen3-4B-Instruct-2507-Q4_K_M.gguf`) to **`Qwen3.5`** (targeting `Qwen3.5-4B` `Q4_K_M`, with `Qwen3.5-2B` as an optional speed baseline).

## Background & Context

- Stage-2 runs via `.runtime/bin/llama-server` (`llama.cpp` `b13171`+) launched by `macos/Sources/SottoApp/Runtime/NativeLLMService.swift` with:
  - `--parallel 1`, `--cache-ram 512`, `--reasoning off`, `cache_prompt: true`, `slot_id: 0`
- Key risks specific to `Qwen3.5` that **must** be verified empirically:
  1. **Hybrid Gated DeltaNet (linear attention) + full-attention architecture**: verify `llama-server` compatibility, `cache_prompt: true` prefix cache hit rate (`cache_n`), and TTFT (`prompt_ms`) across repeated dictations and style switches.
  2. **Chinese filler removal & self-corrections**: community benchmarks (e.g., VoxtMini) found `Qwen3.5` requires few-shot examples to reliably strip Chinese fillers (`嗯、那个`) and resolve self-corrections; Sotto's `Prompts.swift` already includes 2 bilingual few-shot turns — verify whether they are sufficient or need refinement.
  3. **No-translation & no-swallowing guardrails**: ensure `--reasoning off` never leaks `<think>` blocks, never translates Chinese into English, and never drops clauses.
  4. **16 GB Mac memory budget**: verify footprint alongside `qwen3_asr_server`.

## Implementation Checklist

- [x] Confirm `.runtime/bin/llama-server` (`b13171`, or bump `SOTTO_LLAMA_TAG` + SHA-256 in `scripts/fetch_llama_server.sh` if needed) natively loads and runs `Qwen3.5-4B` GGUF without output corruption.
- [x] Add or extend a `llama-server`-compatible benchmark script (based on `bash bench/run.sh llm`) using Sotto's exact `Prompts.swift` messages (Clean mode across `default`/`chat`/`email`/`code` styles, bilingual ZH/EN code-switching, self-corrections, personal dictionary terms, and Command Mode rewrites).
- [x] Run A/B benchmarks comparing:
  - `Qwen3-4B-Instruct-2507-Q4_K_M.gguf` (baseline)
  - `Qwen3.5-4B` (`Q4_K_M` / `imatrix` quant, e.g. from `unsloth`)
  - `Qwen3.5-2B` (`Q4_K_M`, speed/memory comparison)
  - Optional: `Gemma 4 E4B` (English/mixed comparison)
- [x] Record metrics in `bench/results/`:
  - Output quality on all test cases (filler removal, self-correction, no-translation, glossary adherence, Command Mode)
  - Cold TTFT, warm cached TTFT (`prompt_ms`), `cache_n` hit rate, decode TPS, and E2E latency
  - Resident RAM / unified memory footprint (`footprint_mb`)
- [ ] If `Qwen3.5-4B` wins (with any needed prompt/flag adjustments verified):
  - Update `llmGGUFRepo` and `llmGGUFFile` defaults in `macos/Sources/SottoApp/Runtime/SottoConfig.swift`
  - Update `cleanModelName` display trimming in `macos/Sources/SottoApp/MenuBarView.swift`
  - Update `NativeLLMService.swift` flags if any `llama-server` tuning (e.g. flash attention / cache flags) improves `Qwen3.5` stability or speed

## Acceptance Criteria

- [ ] Benchmark report saved in `bench/results/` proving `Qwen3.5` matches or beats `Qwen3-4B-Instruct-2507` on ZH/EN cleanup quality, with verified prefix caching (`cache_n > 64`) and acceptable TTFT/memory on a 16 GB Mac.
- [x] Zero regressions on no-translation, non-empty utterance retention, and `<think>` stripping.
- [ ] `cd macos && swift build` passes with zero errors or warnings.
