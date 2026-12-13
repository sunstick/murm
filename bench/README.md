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

## Tests

`bash tests/run.sh` checks cancellation, SQLite migration, retention, pipeline behavior and metrics. `bash tests/run_notebook_session.sh` additionally requires ffmpeg, the default models and native servers. It synthesizes a temporary recording and tests actual dictation and failure handling in an isolated home.
