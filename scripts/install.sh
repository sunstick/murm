#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
install=yes
for opt in "$@"; do
  case "$opt" in
    --no-install) install=no ;;
    --no-warm) echo "Model warmup now runs only in the app." ;;
    --no-app) echo "The standalone CLI and daemon have been retired. Use --no-install for a local build." >&2; exit 2 ;;
    --help|-h) echo "Usage: bash scripts/install.sh [--no-install]"; exit 0 ;;
    *) echo "Unknown flag: $opt" >&2; exit 2 ;;
  esac
done
[[ "$(uname -sm)" == "Darwin arm64" ]] || { echo "Apple Silicon Mac required" >&2; exit 1; }
xcode-select -p >/dev/null || { echo "Run xcode-select --install" >&2; exit 1; }
for tool in cmake ninja; do
  command -v "$tool" >/dev/null || { echo "Run brew install cmake ninja" >&2; exit 1; }
done
bash "$root/scripts/build_sglang_mlx_asr.sh"
bash "$root/scripts/fetch_llama_server.sh"
if [[ "$install" == yes ]]; then
  bash "$root/macos/scripts/build_app.sh" --install
  echo "Open Sotto and choose Start & Warm to download the models."
else
  bash "$root/macos/scripts/build_app.sh"
fi
