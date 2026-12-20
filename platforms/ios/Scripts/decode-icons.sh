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
decode "PlatformGlyphKg" "$ASSETS/PlatformGlyphKg.imageset/PlatformGlyphKg.png" "86a23fa752178920280675d20d7f01fbdf3d317095a1b12389611508686f6940"
decode "PlatformGlyphKw" "$ASSETS/PlatformGlyphKw.imageset/PlatformGlyphKw.png" "45fa523acecce443c5aa9116ae4a00e2f3c7cd0dc5874849cb0e21bef75e38db"

# Lyrics translation toggle glyphs (512 white-on-transparent template
# images extracted from the user's reference screenshot; filled =
# translation on, outline = off).
decode "TranslateGlyphFilled" "$ASSETS/TranslateGlyphFilled.imageset/TranslateGlyphFilled.png" "2358b104b3caf2d8c5992ce37063aff6991378ac3034f67da91fa5cc1c2bed13"
decode "TranslateGlyphOutline" "$ASSETS/TranslateGlyphOutline.imageset/TranslateGlyphOutline.png" "adcbb6f658a17330711d728bdbbfbcdded3679a4fb0beb2c70550c3806ea64fa"

# Official membership badge artwork (fix172): NetEase/QQ tier
# badges fetched from official CDN URLs (sources recorded in
# the fix172 report). Non-template images; tiers without
# bundled artwork （红胶/听书会员） keep the text fallback.
decode "MembershipBadgeWySVIP" "$ASSETS/MembershipBadgeWySVIP.imageset/MembershipBadgeWySVIP.png" "641bf28a476ef54b3e0918e1811903c3c15c63615c48b9d9aa7222f8beb8f3bc"
decode "MembershipBadgeWyVIP" "$ASSETS/MembershipBadgeWyVIP.imageset/MembershipBadgeWyVIP.png" "cad155af08c2768edcc1d34b2b58e31d835c8e9c898fcec36ecc6667dbcf6c8d"
decode "MembershipBadgeWyLuxuryMusicPack" "$ASSETS/MembershipBadgeWyLuxuryMusicPack.imageset/MembershipBadgeWyLuxuryMusicPack.png" "b421d5f6ba825993a2237372b36c5ef9143244898fef7ca7d3e588924af465cd"
decode "MembershipBadgeWyChangTing" "$ASSETS/MembershipBadgeWyChangTing.imageset/MembershipBadgeWyChangTing.png" "7aa9118da271123e1ea8b7636e8408c39213febf208727deae43a38cc629e6fd"
decode "MembershipBadgeWyMusicPack" "$ASSETS/MembershipBadgeWyMusicPack.imageset/MembershipBadgeWyMusicPack.png" "53c2f64aa4be8452e3bcbd40106f515af89fd2785af96cf4aa28adbb94cd5f43"
decode "MembershipBadgeQQSuper" "$ASSETS/MembershipBadgeQQSuper.imageset/MembershipBadgeQQSuper.png" "6e9763350a7d4cb3b12ccc51cd287650745735e1bfe15b651aca907cfdd4127b"
decode "MembershipBadgeQQGreenDiamondLuxury" "$ASSETS/MembershipBadgeQQGreenDiamondLuxury.imageset/MembershipBadgeQQGreenDiamondLuxury.png" "f18379af2b8d558c55d2ab45d04799be8dfde538974a5c6f39c3ef2a6cbb1d56"
decode "MembershipBadgeQQGreenDiamond" "$ASSETS/MembershipBadgeQQGreenDiamond.imageset/MembershipBadgeQQGreenDiamond.png" "2b259cd7c44f67a10fd265f6791e0699f3f90b9f9ca2f9fa1b46e6065db17c7a"
decode "MembershipBadgeQQLuxuryPaidMusicPack" "$ASSETS/MembershipBadgeQQLuxuryPaidMusicPack.imageset/MembershipBadgeQQLuxuryPaidMusicPack.png" "429743bb1acfe8cc35c2a3beaeb48f43cc4af5c1ac5d0e03cdee957d15bbbe9f"
decode "MembershipBadgeQQPaidMusicPack" "$ASSETS/MembershipBadgeQQPaidMusicPack.imageset/MembershipBadgeQQPaidMusicPack.png" "4b33a97692fb54bca8ec64537fa9ad036ff3c14ee08bcb065d17ab61512224e3"

# macOS Icon Composer bundle layer (build-app.sh).
decode "AppIcon" "$ICON_COMPOSER/AppIcon.png" "ee9f029b1b224ae73494422587ddfcb5648f33b9b394e87354ffa229431fe64d"
