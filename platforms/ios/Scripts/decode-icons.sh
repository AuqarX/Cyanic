#!/bin/bash
# Decodes the Cyanic app icons from base64 text into the PNG locations the
# build consumes. Icons travel as .b64.txt because the snapshot push path
# only carries UTF-8 files; this script materializes the real PNGs in the
# build workspace before XcodeGen/xcodebuild run. Idempotent.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
B64_DIR="$IOS_ROOT/icon-b64"
ASSETS="$IOS_ROOT/ios/KumoneIOS/Assets.xcassets"
APPICONSET="$ASSETS/AppIcon.appiconset"
ICON_COMPOSER="$IOS_ROOT/AppIcon.icon/Assets"

decode() {
  local name="$1" dest="$2" expected="$3"
  mkdir -p "$(dirname "$dest")"
  base64 -D -i "$B64_DIR/$name.b64.txt" -o "$dest"
  local actual
  actual="$(shasum -a 256 "$dest" | awk '{print $1}')"
  if [ "$actual" != "$expected" ]; then
    echo "ERROR: icon checksum mismatch for $dest" >&2
    echo "  expected $expected" >&2
    echo "  actual   $actual" >&2
    exit 1
  fi
  echo "icon ok: $dest"
}

# Home-screen icon (light / dark / tinted appearances, single 1024 size).
decode "AppIcon"        "$APPICONSET/AppIcon.png"        "ee9f029b1b224ae73494422587ddfcb5648f33b9b394e87354ffa229431fe64d"
decode "AppIcon-Dark"   "$APPICONSET/AppIcon-Dark.png"   "bdb76288c3510341019e3654933698ad1e8a6fdef21ebfcd6e8cf4addf2c7fb5"
decode "AppIcon-Tinted" "$APPICONSET/AppIcon-Tinted.png" "4b4dc6c70095ea028c402db3862e5bbbfa13226e35a2553dc0acd2c8991bea58"

# The launch-splash brand artwork copies are retired with the splash;
# the AppIcon masters above remain the only consumers of these PNGs.

# Platform glyph template images (512 white-on-transparent; alpha-only
# tinting via foregroundStyle in PlatformGlyph). The imagesets declare
# template-rendering-intent; PNGs materialize here before actool runs.
decode "PlatformGlyphWy" "$ASSETS/PlatformGlyphWy.imageset/PlatformGlyphWy.png" "c0f8b934e413a5f03e46a833813754de8e20b37672cff2a68b045e6efd0c09d3"
decode "PlatformGlyphTx" "$ASSETS/PlatformGlyphTx.imageset/PlatformGlyphTx.png" "96ddf654ea0b7b1bbe27b6b970d750afde4e2b39c90d31e5e513d9b47528deb6"
decode "PlatformGlyphKg" "$ASSETS/PlatformGlyphKg.imageset/PlatformGlyphKg.png" "1f28c66c9c358e8eeac0ed44f3d9e5743843f767cc9e0c915d90110aaf5cf0ce"
decode "PlatformGlyphSd" "$ASSETS/PlatformGlyphSd.imageset/PlatformGlyphSd.png" "7a0603a0f91eb2831f20af2295effa420fcca5f065c5db17511dbe0b71e51a32"

# Lyrics translation toggle glyphs (512 white-on-transparent template
# images extracted from the user's reference screenshot; filled =
# translation on, outline = off).
decode "TranslateGlyphFilled" "$ASSETS/TranslateGlyphFilled.imageset/TranslateGlyphFilled.png" "2358b104b3caf2d8c5992ce37063aff6991378ac3034f67da91fa5cc1c2bed13"
decode "TranslateGlyphOutline" "$ASSETS/TranslateGlyphOutline.imageset/TranslateGlyphOutline.png" "adcbb6f658a17330711d728bdbbfbcdded3679a4fb0beb2c70550c3806ea64fa"

# macOS Icon Composer bundle layer (build-app.sh).
decode "AppIcon" "$ICON_COMPOSER/AppIcon.png" "ee9f029b1b224ae73494422587ddfcb5648f33b9b394e87354ffa229431fe64d"
