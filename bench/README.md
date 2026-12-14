# Native benchmarks

From the repository root run `bash scripts/install.sh --no-install` once to build the local servers. The runner compiles the app's Swift runtime and prompt templates directly. It uses local inference with fresh default settings. Missing models may download. Run candidates sequentially on the same machine and save each Markdown report separately.

```sh
bash bench/run.sh asr
bash bench/run.sh asr --asr mlx-community/Qwen3-ASR-1.7B-6bit
bash bench/run.sh asr --asr mlx-community/Qwen3-ASR-1.7B-8bit
bash bench/run.sh llm --with-asr
bash bench/run.sh llm --with-asr --gguf /absolute/path/to/candidate.gguf
```

- Stage 1 uses 12 synthetic clips from macOS voices, including five streaming trials. Cached WAVs under `bench/audio/quant/` take precedence. Use `--no-stream` for file decoding only. No personal recordings enter this suite.
- Stage 2 uses 19 cleanup cases and four commands. Rule checks flag likely problems and can miss changes of meaning. Use `--with-asr` to keep the recognizer resident.
- Add `--limit 1` for a smoke test. Repeat runs before using timings to decide on a model. Memory snapshots can miss transient peaks. See the [historical comparison](results/native-2026-12-12.md).

## Stage 1 hotword experiments

```sh
bash bench/run.sh hotwords
bash bench/run.sh hotwords --personal
bash bench/run.sh hotwords --personal --rates
bash bench/run.sh hotwords --personal --live
```

These are local experiments with the default Qwen3-ASR-1.7B model. They leave app settings unchanged. The default list contains 23 public terms. With `--personal`, only dictionary terms are read from SQLite in read-only mode, using the app's sort order. Use the first 24 nonempty terms for the unfiltered variants. The report omits dictionary contents and transcripts. Audio comes from synthetic fixtures, never personal history.

The file suite reuses the same PCM for all four variants and rotates their decoding order. Eight new cases cover Python, a genuine Chinese use of 拍档, everyday Chinese and English. They run alongside the 12 original speech fixtures.

| Variant | Input to Stage 1 |
|---|---|
| A | App baseline, which excludes ASCII-only terms on 1.7B |
| B | Full list after 常用词 |
| C | Full list embedded in a Chinese sentence about possible proper nouns |
| D | B plus an instruction to preserve languages and avoid translation |
| E | C with a language hint inferred from the unprompted live preview, falling back to A when uncertain |

`--live` compares A and E using paced audio, including short full decodes and longer session reuse. E uses macOS language recognition on the non-ASCII letters in mixed previews or on the full ASCII preview for English. It is experimental. A partial preview can misidentify the language. Compare release latency within this run separately from file decode time.

`--rates` repeats the same synthetic question about installing Python dependencies at eight speaking rates. It compares no hint, a single known target word, B and C with the known language set to Chinese. The single-word and known-language conditions use information supplied by the test designer. Success there does not establish automatic selection quality.

Each cell gives expected-term hits and mixed error rate (MER). The summary also counts Python occurrences including repeats and extra insertions. A language flag marks an empty result, loss of more than half the expected Han characters, or Han characters in an English-only result. Review flags separately before attributing them to translation. Timing includes server requests and excludes synthesis. Run without competing inference workloads before drawing performance conclusions.

## Tests

`bash tests/run.sh` checks cancellation, SQLite migration, retention, pipeline behavior and metrics. `bash tests/run_notebook_session.sh` additionally requires ffmpeg, the default models and native servers. It synthesizes a temporary recording and tests actual dictation and failure handling in an isolated home.

## On-demand Refine

Ask Codex to use [`$murm-refine`](../.agents/skills/murm-refine/SKILL.md). Start with aggregate counts. The Swift tool runs locally. It does not call an audio teacher or remote judge. Sharing output or audio with a reviewer needs separate authorization. Without an independent listen, recognition stays unverified.

```sh
bash bench/run.sh refine preview 30
bash bench/run.sh refine list 30
bash bench/run.sh refine show 42
bash bench/run.sh refine archive 42 /private/path/review.json
bash bench/run.sh refine replay asr --id 42 --asr mlx-community/Qwen3-ASR-1.7B-6bit
bash bench/run.sh refine replay llm --id 42 --gguf /absolute/path/to/candidate.gguf
bash bench/run.sh refine replay e2e --id 42
```

Days default to 30. `list` reveals paths and metadata without transcripts. Listen before `show`, which reveals only that record's stage outputs, mode, style and failure stage. These commands read the V1 history database without modifying it. The following example is synthetic. Keep real reviews in private temporary files outside the repo.

```json
{
  "reviewer": "example-v1",
  "confidence": "high",
  "silver_expected": "写成一个 design 文档",
  "asr": "design was heard as 第三",
  "llm": null,
  "terms": ["design"]
}
```

Use a reason string for each confirmed error and null otherwise. Use `control: true` only for explicitly approved correct controls. Recognition errors and controls need a WAV and an independent transcript. A confirmed cleanup error can be archived without audio. Archive copies the history snapshot including dictionary and context to `~/.murm/mistakes.jsonl` and verifies a SHA-256 named WAV under `~/.murm/mistakes/audio/` when available. Repeated reviews update the same source ID and timestamp, retaining earlier judgments. These files persist separately from rolling audio. Keep them private.

Replay prints sensitive text. Repeat `--id` to select cases. Without IDs replay covers the entire archive. `--limit N` takes the first N selected records. ASR replay checks the WAV hash and compares both outputs with the review transcript. LLM replay fixes the original raw input. E2E runs file recognition then cleanup. Both compare against the original pre-snippet output for Clean mode. Commands lack the original selection and are skipped for cleanup. Replay uses current prompts, reconstructs hotwords from the saved glossary, and excludes live streaming, clause overlap, snippet expansion and paste. Check semantic changes separately. A term hit alone cannot establish correctness.

`bash tests/refine.sh --models` runs all three modes against an isolated synthetic archive with the default models. Use `MURM_HOME` to isolate history and archives for other experiments.
