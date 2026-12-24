#!/bin/bash
set -euo pipefail
umask 077
project_dir="$(cd "$(dirname "$0")" && pwd)"
build_native() {
    local prefix
    prefix="$(brew --prefix whisper-cpp)"
    PALMTALK_WHISPER_PREFIX="$prefix" "$project_dir/build.sh"
    echo "Open $project_dir/PalmTalk.app and choose Native Whisper."
}
if [[ ! -x /opt/homebrew/bin/whisper-cli && ! -x /usr/local/bin/whisper-cli ]]; then
    brew install whisper-cpp
fi
model_dir="$HOME/Library/Application Support/PalmTalk"
mkdir -p "$model_dir"
cd "$model_dir"
digest=60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe
verify_model() {
    echo "$digest  $1" | shasum -a 256 --check --status
}
if [[ -f ggml-base.bin ]] && verify_model ggml-base.bin; then
    build_native
    exit 0
fi
temp_file="$(mktemp model.XXXXXX)"
trap 'rm -f "$temp_file"' EXIT
if [[ -f "$HOME/.cache/mi-ao/ggml-base.bin" ]]; then
    cp "$HOME/.cache/mi-ao/ggml-base.bin" "$temp_file"
fi
if ! verify_model "$temp_file"; then
    curl --fail --location --proto '=https' --retry 2 --output "$temp_file" \
        https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.bin
fi
verify_model "$temp_file" || { echo 'Model checksum mismatch.' >&2; exit 1; }
mv "$temp_file" ggml-base.bin
build_native
