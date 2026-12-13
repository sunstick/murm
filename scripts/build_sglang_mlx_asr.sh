#!/usr/bin/env bash
# Build the native MLX speech server with the pinned macOS 14 SDK.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${SOTTO_RUNTIME_DIR:-$PROJECT_ROOT/.runtime}"
WORK="${SOTTO_BUILD_DIR:-$PROJECT_ROOT/.build}"

SGLANG_OMNI_DIR="${SGLANG_OMNI_DIR:-$(dirname "$PROJECT_ROOT")/sglang-omni}"
NATIVE_DIR="$SGLANG_OMNI_DIR/sglang_omni_mlx/native"
DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

test "$(uname -m)" = "arm64" || { echo "Apple Silicon (arm64) is required." >&2; exit 1; }
command -v cmake >/dev/null || { echo "cmake is required (brew install cmake ninja)" >&2; exit 1; }
command -v ninja >/dev/null || { echo "ninja is required (brew install cmake ninja)" >&2; exit 1; }

if [[ ! -d "$NATIVE_DIR" ]]; then
  echo "==> Cloning sgl-project/sglang-omni into $SGLANG_OMNI_DIR ..."
  git clone --no-checkout --filter=blob:none https://github.com/sgl-project/sglang-omni.git "$SGLANG_OMNI_DIR"
  git -C "$SGLANG_OMNI_DIR" checkout --detach 0f70d9c7c41c3e239dc129cb7b2c321e815c92e4
fi

MLX_PKG="$(bash "$PROJECT_ROOT/scripts/fetch_mlx.sh")"
MLX_DIR="$MLX_PKG/share/cmake/MLX"
if [[ ! -f "$MLX_DIR/MLXConfig.cmake" ]]; then
  echo "MLXConfig.cmake not found under $MLX_DIR. Check the native MLX 0.32.5 archive and build cache." >&2
  exit 1
fi

mkdir -p "$WORK" "$OUTPUT/bin"

echo "==> Configuring sglang_omni_mlx native against $MLX_DIR ..."
cmake -S "$NATIVE_DIR" -B "$WORK/cmake" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_SKIP_BUILD_RPATH=ON -DMLX_DIR="$MLX_DIR" \
  -DCMAKE_INSTALL_PREFIX="$OUTPUT" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
  -DCMAKE_OSX_ARCHITECTURES=arm64

echo "==> Building qwen3_asr_server ..."
cmake --build "$WORK/cmake" --target qwen3_asr_server --parallel "${SOTTO_BUILD_JOBS:-4}"
cp -f "$WORK/cmake/qwen3_asr_server" "$OUTPUT/bin/qwen3_asr_server"
install_name_tool -add_rpath "@loader_path" "$OUTPUT/bin/qwen3_asr_server"
codesign --force --sign - "$OUTPUT/bin/qwen3_asr_server"

for f in "$MLX_PKG"/lib/*.dylib "$MLX_PKG"/lib/mlx.metallib; do
  if [[ -e "$f" ]]; then
    cp -fL "$f" "$OUTPUT/bin/$(basename "$f")"
  fi
done

echo "==> Done! Self-contained binaries in $OUTPUT/bin:"
ls -lh "$OUTPUT/bin"
