#!/bin/bash
# Decodes the Cyanic app icons from base64 text into the PNG locations the
# build consumes. Icons travel as .b64.txt because the snapshot push path
# only carries UTF-8 files; this script materializes the real PNGs in the
# build workspace before XcodeGen/xcodebuild run. Idempotent.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
B64_DIR="$IOS_ROOT/icon-b64"
APPICONSET="$IOS_ROOT/ios/KumoneIOS/Assets.xcassets/AppIcon.appiconset"
BRAND_DIR="$IOS_ROOT/Sources/Kumone/BrandIcons"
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

# Startup / in-app brand artwork (same 1024 masters, light + dark).
decode "AppIcon"      "$BRAND_DIR/BrandAppIcon.png"     "ee9f029b1b224ae73494422587ddfcb5648f33b9b394e87354ffa229431fe64d"
decode "AppIcon-Dark" "$BRAND_DIR/BrandAppIconDark.png" "bdb76288c3510341019e3654933698ad1e8a6fdef21ebfcd6e8cf4addf2c7fb5"

# macOS Icon Composer bundle layer (build-app.sh).
decode "AppIcon" "$ICON_COMPOSER/AppIcon.png" "ee9f029b1b224ae73494422587ddfcb5648f33b9b394e87354ffa229431fe64d"
