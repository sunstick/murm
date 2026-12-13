# Historical measurements from the retired MLX worker

These numbers describe the old daemon and its test setup. For the current stack see [native architecture](architecture-and-benchmark.md).

## 2. Empirical Benchmark Results (Apple M2 · 16 GB)

All benchmarks were executed locally using the 5 bilingual/English 16 kHz mono PCM WAV clips in `bench/audio/manifest.json` (durations: `4.53s`, `11.85s`, `12.33s`, `25.14s`, `9.99s`), covering ZH/EN code-switching, technical jargon (`sglang-omni`, `Qwen3-ASR`, `MLX`, `local daemon`, `Unix socket`, `OpenAI-compatible`, `C++`), filler words (`嗯、那个、就是、uh`), self-corrections (`三点，哦不对，四点`; `we use, wait no, that we recommend`), and spoken numbered lists (`第一...第二...第三...`).

### 2.1 Stage 1 · Native `sglang_omni_mlx` ASR Servers (Offline HTTP `/v1/audio/transcriptions`)

| Model (`sglang_omni_mlx` binary) | Startup | Steady CPU RSS | 4.53s clip | 12.33s clip | 25.14s clip | Avg Latency | Avg RTF | ZH/EN Code-Switching Quality |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`SenseVoiceSmall`** (`sensevoice_server`) | 0.85s | ~40 MB (Peak 125 MB) | **59 ms** | **121 ms** | **255 ms** | **155 ms** | **0.013** | Poor on English tech terms (`inence stack`, `cang omni`, `open eyecomp`, `Apple Silic`) |
| **`Qwen3-ASR-0.6B-4bit`** (`qwen3_asr_server`, default) | 1.49s | ~507 MB (Peak 655 MB) | **383 ms** | **945 ms** | **1,926 ms** | **993 ms** | **0.079** | Strong ZH/EN (`inference stack`, `Unix socket`, `OpenAI compatible`, `unload`) |
| **`Qwen3-ASR-0.6B-4bit`** (+ hotword `prompt`) | 1.49s | **~507 MB** | **422 ms** | **850 ms** | **1,750 ms** | **934 ms** | **0.077** | **Best balance**: nailed `sglang omni`, `local daemon`, `MLX`, `Unix socket`, `OpenAI compatible` |
| **`Qwen3-ASR-1.7B-4bit`** (`qwen3_asr_server`, default) | 1.16s | ~1,595 MB | 1,208 ms | 3,287 ms | 7,754 ms | 3,719 ms | 0.286 | Slightly cleaner numbers/English (`0.6B`, `four-bit`), but **3.7× slower** and **3.1× RAM** |
| **`Qwen3-ASR-1.7B-4bit`** (+ hotword `prompt`) | 1.16s | ~1,599 MB | 2,496 ms | 4,115 ms | 7,697 ms | 4,202 ms | 0.359 | **⚠️ Regression**: English-heavy prompt caused Clip 03 (Chinese) to be translated into English |
| **`Whisper-large-v3-turbo`** (`whisper_server`, fp16) | 1.25s | ~770 MB (Peak 1,463 MB) | 4,819 ms | 4,450 ms | 4,941 ms | 4,364 ms | 0.467 | Slowest on short clips (fixed 30s mel window); garbles `PR→T-R`, `OpenAI→OpenEye`, `空闲→控弦`; `language=zh` hallucinates on EN clip |

**Winner**: **`Qwen3-ASR-0.6B-4bit` on `qwen3_asr_server`** — 4.7× faster than Whisper, ~3× smaller and ~4× faster than `1.7B`, supports custom vocabulary `prompt`, and supports native `/v1/realtime` streaming.

### 2.2 Stage 2 · Local LLM Post-Processing (`mlx_lm.server`, Streaming SSE)

Inputs were actual raw outputs from `Qwen3-ASR-0.6B-4bit (+ hotwords)`.

| Model | Startup | CPU RSS | Avg TTFT | 4.5s clip | 12s clip | 25s clip | Decode Speed | Cleanup Quality Observations |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`Qwen3-1.7B-4bit`** (`enable_thinking=False`) | 2.52s | ~638 MB | **405 ms** | **390 ms** | **1,080–1,266 ms** | **2,681 ms** | **32–39 tok/s** | Fast & lightweight, **but** dropped sentence openings (`帮我把本地语音输入的`, `Can you please`) and missed English self-correction |
| **`Qwen3-4B-Instruct-2507-4bit`** | 5.10s | ~1,835 MB | 1,151 ms | 1,366 ms | 2,894–4,438 ms | 10,076 ms | 10.4–15.2 tok/s | **Far stronger comprehension**: resolved ZH & EN self-corrections, repaired ASR errors (`for big quantized` → `four-bit quantized`, `C加加` → `C++`, `README`), slightly over-formalized tone due to prompt wording |

### 2.3 Dual-Server Concurrent End-to-End Benchmark (True Unified Memory Footprint)

Both `qwen3_asr_server` and `mlx_lm.server` running simultaneously on M2 16 GB. True Apple Silicon physical footprint measured via macOS `top -stats pid,mem` (captures Metal GPU buffers that `ps -o rss=` misses).

| Concurrent Stack | ASR Footprint (RSS) | LLM Footprint (RSS) | **Combined Footprint** | Short (4.5s) E2E | Medium (10–12s) E2E | Long (25.1s) E2E |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **`Qwen3-ASR-0.6B-4bit` + `Qwen3-1.7B-4bit`** | 747 MB (720 MB) | 1,533 MB (691 MB) | **2.28 GB** | 1.48 s | 3.40–3.71 s | 7.09 s |
| **`Qwen3-ASR-0.6B-4bit` + `Qwen3-4B-Instruct-2507-4bit`** | 747 MB (367 MB) | 2,877 MB (1,831 MB) | **3.62 GB** | **1.59 s** (`495ms + 1095ms`) | **3.13–3.88 s** | **7.80 s** (`1584ms + 6217ms`) |

### 2.4 Phase 1 Verified Live Streaming (`/v1/realtime` Final Reuse) + Persistent KV Prefix Cache

After implementing `sottod` with `qwen3_asr_server`'s `/v1/realtime` WebSocket + Final Reuse and `sotto.llm_worker`'s O(1) persistent system-prompt KV prefix cache (`532` cached prefix tokens derived via dual-sentinel LCP), end-to-end latency on M2 16 GB dropped dramatically:

| Test Case (`Qwen3-ASR-0.6B-4bit` + `Qwen3-4B-Instruct-2507-4bit`) | Without KV Cache | **With KV Prefix Cache (Hit)** | Speedup |
| :--- | :---: | :---: | :---: |
| **Live stream · 4.53s bilingual (`clean`)** | 3,486 ms | **`934.1 ms`** (`ASR 183 ms` + `LLM 751 ms`) | **3.7×** |
| **Live stream · 11.85s filler/self-correct (`clean`)** | 3,928 ms | **`2,029.4 ms`** (`ASR 370 ms` + `LLM 1,655 ms`, TTFT `551 ms`) | **1.9×** |
| **Offline file · 4.53s bilingual (`clean`)** | 3,791 ms | **`1,119.7 ms`** (`ASR 348 ms` + `LLM 768 ms`, TTFT `287 ms`) | **3.4×** |
| **Offline file · 11.85s bilingual (`clean`)** | 4,133 ms | **`1,702.7 ms`** (`ASR 471 ms` + `LLM 1,227 ms`, TTFT `442 ms`) | **2.4×** |
| **Offline file · 9.99s English (`clean`)** | 4,369 ms | **`1,819.1 ms`** | **2.4×** |
| **Offline file · 4.53s bilingual (`raw`, no LLM)** | 246 ms | **`249.5 ms`** | — |
| **Warm dual-server unified memory → after `sotto unload --target llm`** | — | **`3,343 MB` → `776 MB`** | **-2.57 GB instant** |

### 2.5 Phase 2 Verified Clause-Level Streaming Pipelining & Command Mode

Running the 25.14s long dictation clip (`04_long_list_dictation.wav`) in real-time over `/v1/dictate/stream` (`Qwen3-ASR-0.6B-4bit` + `Qwen3-4B-Instruct-2507-4bit`):

| Mode | Pipelined Clauses Reused | Release ASR | **Release Stage-2 LLM** | **Total Release E2E** | Unified Mem (3 LRU prefixes) |
| :--- | :---: | :---: | :---: | :---: | :---: |
| `pipeline=False` (Phase 1) | 0 / 0 | 665.0 ms | 3,739.5 ms | 4,412.3 ms | 3,349 MB |
| **`pipeline=True` (Phase 2)** | **4 / 4** | 1,457.2 ms | **`200.4 ms` (18.7× faster)** | **`1,659.2 ms` (2.66× faster)** | 3,577 MB |
| **Voice Command Mode (`sotto cmd`, warm KV hit)** | — | — | **`880.6 ms`** | **`880.6 ms`** | 3,577 MB |

---

## 3. Five Key Engineering Discoveries from Real Hardware Testing

1. **Building `sglang_omni_mlx/native` without full Xcode**:
   - The official `build_runtime.sh` tries to compile MLX Metal kernels from source via `xcrun -sdk macosx metal`, which fails if only Xcode Command Line Tools are installed.
   - Installing `mlx==0.32.5` via `uv` provides prebuilt `libmlx.dylib`, `mlx.metallib`, headers, and `MLXConfig.cmake` matching `CMakeLists.txt`'s exact `0.32.5` requirement. Linking `sglang_omni_mlx/native` directly against it compiled all 4 C++ ASR servers cleanly in under 2 minutes with zero Xcode download (~15 GB saved).
2. **`--cache-limit-mb 256` on `qwen3_asr_server` is essential on 16 GB RAM**:
   - Without a cache limit, MLX retains freed Metal activation/KV buffers across long recordings (several GB). Capping it at `256 MB` held `qwen3_asr_server` steady at **741–747 MB** total physical footprint across the entire benchmark with zero slowdown.
3. **CPU RSS lies about Metal memory on Apple Silicon**:
   - `mlx_lm.server` with `Qwen3-1.7B-4bit` showed `691 MB` CPU RSS while actual unified memory footprint was `1,533 MB`; `Qwen3-4B` showed `1,831 MB` RSS vs `2,877 MB` footprint. Always monitor `phys_footprint` / `top MEM` in `sottod` telemetry.
4. **`Qwen3-ASR-1.7B` has a hotword-prompt translation trap**:
   - Passing a mostly-English hotword list in `prompt` caused `1.7B` to translate Chinese speech into English. Keep ASR `prompt` minimal (or bilingual-balanced) and let Stage 2 LLM own heavy glossary normalization (`Slack Omni` → `sglang-omni`, `PER` → `PR`, `C加加` → `C++`).
5. **Offline full-clip ASR + full-clip LLM rewrite cannot hit <1s on long dictation — Streaming + Clause Pipelining can**:
   - On a 25s clip, offline ASR took `1.58s` and 4B LLM took `6.22s` (re-generating ~110 tokens sequentially).
   - **How to get release-to-paste under `0.6–1.0s`**:
     1. **Stream audio during speech via `qwen3_asr_server`'s `/v1/realtime` WebSocket** (`input_audio_buffer.append` → periodic preview → `final_reuse` KV/prefix verification on release). Only the trailing ~1–2s is decoded on key-up (**~200–350 ms**).
     2. **Clause-level Stage 2 pipelining**: On pauses detected by VAD/sentence boundaries during longer speech, dispatch finalized clauses to Stage 2 *while the user is still speaking*. On key-up, Stage 2 only cleans the final clause (~15–25 tokens → **~400–800 ms**).
     3. **Persistent System-Prompt KV Prefix Caching**: Keep the static system prompt + personal dictionary cached in KV memory across dictation turns, cutting LLM TTFT from `~800 ms` down to **`~100–180 ms`**.
     4. **Strict Minimal-Edit Dictation Prompt + 2 Few-Shot Examples**: Prevent both `1.7B`'s prefix-dropping and `4B`'s over-formalization, and allow a **Fast Mode** (ASR + deterministic regex/glossary normalizer = **<300 ms** after key-up) alongside **Polish Mode** (ASR + LLM).

---
