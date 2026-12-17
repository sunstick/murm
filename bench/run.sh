#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
runtime_dir="$PWD/.runtime/bin"
if [[ ! -x "$runtime_dir/llama-server" && -x "/Applications/Murm.app/Contents/Resources/runtime/bin/llama-server" ]]; then
  runtime_dir="/Applications/Murm.app/Contents/Resources/runtime/bin"
fi
export MURM_ASR_BINARY="${MURM_ASR_BINARY:-$runtime_dir/qwen3_asr_server}"
export MURM_LLAMA_BINARY="${MURM_LLAMA_BINARY:-$runtime_dir/llama-server}"
mkdir -p .build
bin=.build/native-bench
sources=(macos/Sources/MurmApp/{Models,CrashDiagnostics,Runtime/*}.swift bench/*.swift)
for file in "${sources[@]}" "$0"; do
  if [[ ! -x "$bin" || "$file" -nt "$bin" ]]; then
    swiftc -D MURM_BENCH "${sources[@]}" -o "$bin"
    break
  fi
done
exec "$bin" "$@"
