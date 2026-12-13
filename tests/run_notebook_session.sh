#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export SOTTO_HOME="$work"
unset SOTTO_ASR_BINARY SOTTO_LLAMA_BINARY
gguf="$HOME/.sotto/models/gguf/Qwen3-4B-Instruct-2507-Q4_K_M.gguf"
test -f "$gguf"
say -v Tingting -o "$work/sample.aiff" '用 Docker 跑一下 llama server。'
ffmpeg -loglevel error -i "$work/sample.aiff" -ar 16000 -ac 1 -f s16le "$work/sample.pcm"
swiftc tests/notebook_session.swift macos/Sources/SottoApp/{Models,Runtime/*}.swift -o "$work/session"
"$work/session" "$work/sample.pcm" "$gguf"
