#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .cache
export CLANG_MODULE_CACHE_PATH="$PWD/.cache/clang"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.cache/spm-mod"
swift test --cache-path .cache/spm --config-path .cache/config --security-path .cache/security "$@"
