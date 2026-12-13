# Sotto Task Queue (`todos/`)

Each file in this directory is a self-contained, independent engineering task designed to be executed by a single agent (or in parallel by an agent swarm).

## Tasks

| Task | Title | Priority | Status | Primary Files |
|---|---|---|---|---|
| [01-auto-mistake-notebook.md](./01-auto-mistake-notebook.md) | Automated Mistake Notebook & Regression Eval | Medium | `todo` | `NativeEngine.swift`, `SottoStore.swift`, `SottoConfig.swift`, `bench/` |
| [02-upgrade-asr-6bit-8bit.md](./02-upgrade-asr-6bit-8bit.md) | Upgrade Stage-1 ASR to 8-bit or 6-bit | Medium | `todo` | `SottoConfig.swift`, `MenuBarView.swift`, `bench/bench_asr.py` |
| [03-upgrade-llm-qwen35.md](./03-upgrade-llm-qwen35.md) | Upgrade Stage-2 LLM to Qwen 3.5 | Medium | `todo` | `SottoConfig.swift`, `MenuBarView.swift`, `Prompts.swift`, `bench/bench_llm.py` |
| [04-native-runtime-concurrency-fixes.md](./04-native-runtime-concurrency-fixes.md) | Fix Post-`v0.4.0` Native Runtime Concurrency Edge Cases | High | `implemented · partial verification` | `HFModelStore.swift`, `AppController.swift`, `NativeASRSupervisor.swift` |

## Parallel / Swarm Notes

- **Zero-conflict pair**: `04-native-runtime-concurrency-fixes` touches only `HFModelStore.swift`, `AppController.swift`, and `NativeASRSupervisor.swift`, so it can run completely in parallel with `01`, `02`, and `03`.
- **Shared config touchpoint**: `01`, `02`, and `03` may each edit `SottoConfig.swift` (and `02`/`03` may touch `MenuBarView.swift` model-name trimming). If running in parallel with isolated worktrees/branches, keep config edits minimal and merge cleanly.
- **Suggested order for model upgrades**: `02` and `03` can benchmark independently right away using `bench/`, and can be re-validated against real-world clips once `01` starts collecting data.
