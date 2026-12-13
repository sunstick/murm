#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
export MURM_ASR_BINARY="$PWD/.runtime/bin/qwen3_asr_server"
export MURM_LLAMA_BINARY="$PWD/.runtime/bin/llama-server"
mkdir -p .build
bin=.build/native-bench
sources=(macos/Sources/MurmApp/{Models,Runtime/*}.swift bench/*.swift)
for file in "${sources[@]}" "$0"; do
  if [[ ! -x "$bin" || "$file" -nt "$bin" ]]; then
    swiftc -D MURM_BENCH "${sources[@]}" -o "$bin"
    break
  fi
done
exec "$bin" "$@"
