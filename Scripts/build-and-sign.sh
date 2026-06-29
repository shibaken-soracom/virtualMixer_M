#!/bin/bash
# Build vmixer and sign it.
#
# SwiftPM applies an ad-hoc signature by default, whose identity changes on every build —
# macOS then treats each rebuild as a new app and can drop TCC (microphone / audio-capture)
# grants. Signing with a STABLE identity keeps permissions across rebuilds.
#
# NOTE: signing with a real (Apple Development / Developer ID) identity needs access to the
# signing key's private key, which requires an unlocked login keychain and may prompt for
# approval. In a headless / automated shell this fails with `errSecInternalComponent`; run
# this script in an interactive terminal (e.g. type `! Scripts/build-and-sign.sh` in Claude
# Code) when you want a stable signature. If the stable identity is unavailable, the script
# falls back to ad-hoc signing so the binary still runs (when launched from a terminal, TCC
# attributes audio/mic permission to the terminal app anyway, so ad-hoc is fine for dev).
#
# Usage: Scripts/build-and-sign.sh [debug|release]
set -euo pipefail

CONFIG="${1:-debug}"
cd "$(dirname "$0")/.."

IDENTITY="${VMIXER_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/{print $2; exit}')"
fi

swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/vmixer"

signed=""
if [[ -n "$IDENTITY" ]]; then
    if codesign --force --sign "$IDENTITY" \
            --entitlements vmixer.entitlements \
            --options runtime \
            "$BIN" 2>/dev/null; then
        signed="$IDENTITY"
    else
        echo "warn: could not sign with '$IDENTITY' (keychain locked / non-interactive?). Falling back to ad-hoc." >&2
    fi
fi

if [[ -z "$signed" ]]; then
    codesign --force --sign - --entitlements vmixer.entitlements "$BIN"
    signed="ad-hoc"
fi

echo "signed '$BIN' with: $signed"
codesign -dvv "$BIN" 2>&1 | sed -n '1,5p'
