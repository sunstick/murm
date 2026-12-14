# Murm native architecture

The SwiftUI menu bar app captures mono PCM at 16 kHz. [NativeEngine](../macos/Sources/MurmApp/Runtime/NativeEngine.swift) coordinates recording, model startup and teardown. Its workers bind to loopback on dynamically assigned ports. They are private implementation details.

1. [NativeASRSupervisor](../macos/Sources/MurmApp/Runtime/NativeASRSupervisor.swift) runs sglang-omni’s C++ MLX speech server. The default model is Qwen3-ASR-1.7B-6bit. An existing `asr_model_repo` in the local configuration overrides the default. WebSocket previews run during speech. On release, audio up to five seconds uses full decoding. Longer audio normally reuses the realtime session. If previews fail, the complete WAV can still be decoded.
2. [NativeLLMService](../macos/Sources/MurmApp/Runtime/NativeLLMService.swift) runs llama-server with gemma-4-E4B-it Q4_K_M, one slot, prefix caching and reasoning disabled. An existing `llm_gguf_repo` or `llm_gguf_file` in the local configuration overrides the default. Raw mode bypasses generation. Optional clause pipelining overlaps cleanup with recognition. Commands rewrite a selection. Configuring a remote cleanup endpoint can send text outside the Mac.
3. [MurmStore](../macos/Sources/MurmApp/Runtime/MurmStore.swift) keeps SQLite history, vocabulary and snippets. Recordings have separate retention and disk limits. See [recording settings](../README.md#local-history-and-recording-retention). The app never runs automatic background review.

## Builds

The source installer checks out sglang-omni beside the repo when no checkout exists. The MLX Metal 0.32.5 distribution is a ZIP-compatible wheel. [fetch_mlx.sh](../scripts/fetch_mlx.sh) verifies the pinned SHA-256, then extracts headers, CMake metadata and native Metal libraries into the build cache. No package installation or interpreter is involved. The ignored .build cache can include unused upstream scripts from the SDK and CMake dependencies. A custom llama.cpp tag requires a matching SHA-256. Packaging uses the release executable reported by SwiftPM for that architecture.

## Measurements

Use [native benchmarks](../bench/README.md) for the current models. Compare accuracy and release latency on identical clips. Measure file decode and paced streaming separately. The [older experiments](historical-mlx-benchmarks.md) used a different worker and model defaults, so their timings do not describe the current app.
