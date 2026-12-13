#!/usr/bin/env bash
# The upstream Metal archive contains a complete native SDK. Extract just its CMake
# files, C++ headers and runtime, without installing a language package manager.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cache="${SOTTO_BUILD_DIR:-$root/.build}/native-mlx"
url="https://files.pythonhosted.org/packages/82/9f/de0f97f5f59cef6335c5a22ce9f262da0f1743f70e7ab080286f5fb3bdee/mlx_metal-0.32.5-py3-none-macosx_14_0_arm64.whl"
sha=c662c3543b9c5da2cbe121269cdf099d14447a48dac2d4d3e96965df3629c787
mkdir -p "$cache"
sdk="$cache/$sha"
if [[ ! -f "$sdk/ready" ]]; then
  tmp=$(mktemp -d "$cache/stage.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT
  if [[ ! -f "$cache/$sha.zip" ]]; then
    curl -fsSL --retry 3 "$url" -o "$tmp/metal.zip"
    echo "$sha  $tmp/metal.zip" | shasum -a 256 -c - >&2
    mv "$tmp/metal.zip" "$cache/$sha.zip"
  fi
  echo "$sha  $cache/$sha.zip" | shasum -a 256 -c - >&2
  unzip -qo "$cache/$sha.zip" 'mlx/include/*' 'mlx/lib/*' 'mlx/share/cmake/*' -d "$tmp"
  test -f "$tmp/mlx/share/cmake/MLX/MLXConfig.cmake"
  test -f "$tmp/mlx/lib/libmlx.dylib"
  touch "$tmp/mlx/ready"
  mv "$tmp/mlx" "$sdk"
fi
echo "$sdk"
