#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
export SOTTO_ASR_BINARY="$PWD/.runtime/bin/qwen3_asr_server"
export SOTTO_LLAMA_BINARY="$PWD/.runtime/bin/llama-server"
mkdir -p .build
bin=.build/native-bench
sources=(macos/Sources/SottoApp/{Models,Runtime/*}.swift bench/*.swift)
for file in "${sources[@]}" "$0"; do
  if [[ ! -x "$bin" || "$file" -nt "$bin" ]]; then
    swiftc -D SOTTO_BENCH "${sources[@]}" -o "$bin"
    break
  fi
done
exec "$bin" "$@"
