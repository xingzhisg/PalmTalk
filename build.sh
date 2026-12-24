#!/bin/bash
set -eo pipefail
cd "$(dirname "$0")"
minimum=$(plutil -extract LSMinimumSystemVersion raw Info.plist)
staging=$(mktemp -d "$PWD/.bundle.XXXXXX")
trap 'rm -rf "$staging"' EXIT
app="$staging/PalmTalk.app"
prefix="${PALMTALK_WHISPER_PREFIX:-}"
flags=()
if [[ -n "$prefix" ]]; then
    test -f "$prefix/include/whisper.h"
    test -f "$prefix/lib/libwhisper.dylib"
    flags=(-I "$PWD/Native" -Xcc "-I$prefix/include" -L "$prefix/lib" -lwhisper -Xlinker -rpath -Xlinker "$prefix/lib")
    ggml="$(dirname "$prefix")/ggml/include"
    if [[ -d "$ggml" ]]; then
        flags+=(-Xcc "-I$ggml")
    fi
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
binary="$app/Contents/MacOS/PalmTalk"
swiftc "${flags[@]}" -target "$(uname -m)-apple-macosx$minimum" -swift-version 6 -module-cache-path "$PWD/.cache" -O Sources/*.swift -o "$binary"
actual=$(vtool -show-build "$binary" | awk '$1 == "minos" {print $2}')
if [[ "$actual" != "$minimum" ]]; then
    echo "Expected macOS $minimum, but executable requires $actual" >&2
    exit 1
fi
cp Info.plist "$app/Contents/"
cp -R Notices "$app/Contents/Resources/"
codesign --force --sign - "$app"
codesign --verify --strict "$app"

if [[ -e PalmTalk.app ]]; then
    mv PalmTalk.app "$staging/old.app"
fi
if ! mv "$app" PalmTalk.app; then
    if [[ -d "$staging/old.app" ]]; then mv "$staging/old.app" PalmTalk.app; fi
    exit 1
fi
