#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
src=macos/Sources/MurmApp
swiftc tests/{download_cancel,SlowDownloadServer}.swift "$src"/Runtime/{MurmConfig,HFModelStore}.swift -o "$work/download"
"$work/download"
swiftc tests/notebook.swift "$src"/{Models,Runtime/Prompts,Runtime/MurmConfig,Runtime/MurmStore}.swift -o "$work/store"
"$work/store"
swiftc tests/runtime_checks.swift bench/Shared.swift "$src"/{Models,CrashDiagnostics,Runtime/*}.swift -o "$work/checks"
"$work/checks"
bash tests/refine.sh
