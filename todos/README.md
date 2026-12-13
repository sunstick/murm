# Sotto Task Queue (`todos/`)

Each file in this directory is a self-contained, independent engineering task designed to be executed by a single agent (or in parallel by an agent swarm).

## Tasks

| Task | Title | Priority | Status | Primary Files |
|---|---|---|---|---|
| [01-auto-mistake-notebook.md](./01-auto-mistake-notebook.md) | Automated Mistake Notebook & Regression Eval | Medium | `V1 shipped locally · synthetic replay tested` | `NativeEngine.swift`, `SottoStore.swift`, `SottoConfig.swift`, `bench/` |
| [02-upgrade-asr-6bit-8bit.md](./02-upgrade-asr-6bit-8bit.md) | Upgrade Stage-1 ASR to 8-bit or 6-bit | Medium | `evaluated · keep 4bit` | `SottoConfig.swift`, `MenuBarView.swift`, `bash bench/run.sh asr` |
| [03-upgrade-llm-qwen35.md](./03-upgrade-llm-qwen35.md) | Upgrade Stage-2 LLM to Qwen 3.5 | Medium | `evaluated · keep Qwen3` | `SottoConfig.swift`, `MenuBarView.swift`, `Prompts.swift`, `bash bench/run.sh llm` |
| [04-native-runtime-concurrency-fixes.md](./04-native-runtime-concurrency-fixes.md) | Fix Post-`v0.4.0` Native Runtime Concurrency Edge Cases | High | `implemented · partial verification` | `HFModelStore.swift`, `AppController.swift`, `NativeASRSupervisor.swift` |

## Verification · 2026-12-12

[Native results](../bench/results/native-2026-12-12.md) · [Reproduction and notebook instructions](../bench/README.md)

- Both Swift configurations build with no Swift diagnostics. The default linker reports two missing Command Line Tools search paths.
- The notebook ran through all three modes on synthetic audio with real native inference and a fixture review. Independent audio judgment remains unverified.
- The shared download test passed. Interactive Esc, unload and quit flows still need a manual smoke test.
