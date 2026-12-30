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

# Platform glyph template images (192 white-on-transparent, fix242 downscaled
# from 512 for IPA size; display size is ~20pt so 192px stays >3x; alpha-only
# tinting via foregroundStyle in PlatformGlyph). The imagesets declare
# template-rendering-intent; PNGs materialize here before actool runs.
decode "PlatformGlyphWy" "$ASSETS/PlatformGlyphWy.imageset/PlatformGlyphWy.png" "a948fef6249706bc3e5054562dc6f7ee8e5ea4b243e99dc5955915383e9573d1"
decode "PlatformGlyphTx" "$ASSETS/PlatformGlyphTx.imageset/PlatformGlyphTx.png" "6e16930c45f431abce66de9e7631c2659169852a35dadbd601408caf16ea7619"
decode "PlatformGlyphKg" "$ASSETS/PlatformGlyphKg.imageset/PlatformGlyphKg.png" "d55a18eec5ad3aba009858393d0a72aa0099ceef7709333a32d33a0549badcb9"
decode "PlatformGlyphKw" "$ASSETS/PlatformGlyphKw.imageset/PlatformGlyphKw.png" "95544a73e1f87ce9334116a17c196106c9cdbf3a3dcfc08df26c91bf3cba9b00"
decode "PlatformGlyphQs" "$ASSETS/PlatformGlyphQs.imageset/PlatformGlyphQs.png" "be86d34e1c5546aab4f45b968cca859e54c7166c35d65315c06a6d80d5372f67"

# fix192: the home-screen widget extension carries its own copy of
# the platform glyphs (extension bundles cannot read the app asset
# catalog); same b64 sources, same checksums.
WIDGET_ASSETS="$IOS_ROOT/ios/EchoMusicWidget/Assets.xcassets"
decode "PlatformGlyphWy" "$WIDGET_ASSETS/PlatformGlyphWy.imageset/PlatformGlyphWy.png" "a948fef6249706bc3e5054562dc6f7ee8e5ea4b243e99dc5955915383e9573d1"
decode "PlatformGlyphTx" "$WIDGET_ASSETS/PlatformGlyphTx.imageset/PlatformGlyphTx.png" "6e16930c45f431abce66de9e7631c2659169852a35dadbd601408caf16ea7619"
decode "PlatformGlyphKg" "$WIDGET_ASSETS/PlatformGlyphKg.imageset/PlatformGlyphKg.png" "d55a18eec5ad3aba009858393d0a72aa0099ceef7709333a32d33a0549badcb9"
decode "PlatformGlyphKw" "$WIDGET_ASSETS/PlatformGlyphKw.imageset/PlatformGlyphKw.png" "95544a73e1f87ce9334116a17c196106c9cdbf3a3dcfc08df26c91bf3cba9b00"
decode "PlatformGlyphQs" "$WIDGET_ASSETS/PlatformGlyphQs.imageset/PlatformGlyphQs.png" "be86d34e1c5546aab4f45b968cca859e54c7166c35d65315c06a6d80d5372f67"

# Lyrics translation toggle glyphs (192 white-on-transparent template, fix242
# images extracted from the user's reference screenshot; filled =
# translation on, outline = off).
decode "TranslateGlyphFilled" "$ASSETS/TranslateGlyphFilled.imageset/TranslateGlyphFilled.png" "c9908b65d3816546873aa2afaf7d2622a8b80a242daa6834f288a84e0ce41772"
decode "TranslateGlyphOutline" "$ASSETS/TranslateGlyphOutline.imageset/TranslateGlyphOutline.png" "9667f294a19fe89b64b567ba59233d5046e0e52b62e18a43fd61eeb1cae54771"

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

# Official membership badge artwork, leveled tiers (fix173):
# NetEase redVipLevel 1-7 / SVIP 1-7 and QQ lv-icon tiers
# (vip/svip 1-9, pay packs 1-8) fetched from official CDN
# URLs (sources recorded in the fix173 report).
decode "MembershipBadgeQQGreenDiamond1" "$ASSETS/MembershipBadgeQQGreenDiamond1.imageset/MembershipBadgeQQGreenDiamond1.png" "2b259cd7c44f67a10fd265f6791e0699f3f90b9f9ca2f9fa1b46e6065db17c7a"
decode "MembershipBadgeQQGreenDiamond2" "$ASSETS/MembershipBadgeQQGreenDiamond2.imageset/MembershipBadgeQQGreenDiamond2.png" "9c33dc0567117f233634be1b820b43f38d0e516d930d2bdcaf7312fbcc8183b4"
decode "MembershipBadgeQQGreenDiamond3" "$ASSETS/MembershipBadgeQQGreenDiamond3.imageset/MembershipBadgeQQGreenDiamond3.png" "804d141d2d178d9aa134bb63911064e1843d052b7dcfabdacec71e56c73ed77c"
decode "MembershipBadgeQQGreenDiamond4" "$ASSETS/MembershipBadgeQQGreenDiamond4.imageset/MembershipBadgeQQGreenDiamond4.png" "763fe47ebee2b69140a5a6022eda0acfa6164459b71b23a767fbe028c52739a1"
decode "MembershipBadgeQQGreenDiamond5" "$ASSETS/MembershipBadgeQQGreenDiamond5.imageset/MembershipBadgeQQGreenDiamond5.png" "59bdd59f1749d281210e6c16616c6a1985301d667ae599758f2ec725ae6d4f06"
decode "MembershipBadgeQQGreenDiamond6" "$ASSETS/MembershipBadgeQQGreenDiamond6.imageset/MembershipBadgeQQGreenDiamond6.png" "45d02edc03ba886403ad32fed64162b554e9f2e81bc11840c085f56ca755a254"
decode "MembershipBadgeQQGreenDiamond7" "$ASSETS/MembershipBadgeQQGreenDiamond7.imageset/MembershipBadgeQQGreenDiamond7.png" "3d49c2f0d94968306df8b223b2570bfd527351669a030a77c4730eeada8ae084"
decode "MembershipBadgeQQGreenDiamond8" "$ASSETS/MembershipBadgeQQGreenDiamond8.imageset/MembershipBadgeQQGreenDiamond8.png" "4129d2c51ac5e22f6d4cd283526d4897e09a6e377f496e245ebcb66a95f5f9a7"
decode "MembershipBadgeQQGreenDiamond9" "$ASSETS/MembershipBadgeQQGreenDiamond9.imageset/MembershipBadgeQQGreenDiamond9.png" "d84ad1e8fd39beecd551f9e82124e166f282b771c3f919c96cbfc07deee13043"
decode "MembershipBadgeQQGreenDiamondLuxury1" "$ASSETS/MembershipBadgeQQGreenDiamondLuxury1.imageset/MembershipBadgeQQGreenDiamondLuxury1.png" "f18379af2b8d558c55d2ab45d04799be8dfde538974a5c6f39c3ef2a6cbb1d56"
decode "MembershipBadgeQQGreenDiamondLuxury2" "$ASSETS/MembershipBadgeQQGreenDiamondLuxury2.imageset/MembershipBadgeQQGreenDiamondLuxury2.png" "aa350d00add4833f77de9b1e2b60593734039f309529d8db11d514210b1c6d5d"
decode "MembershipBadgeQQGreenDiamondLuxury3" "$ASSETS/MembershipBadgeQQGreenDiamondLuxury3.imageset/MembershipBadgeQQGreenDiamondLuxury3.png" "33f5c86bf7ffa9931973a11c3e2c4695aeb7205d7f76cdd102e90928ef2c9a3e"
decode "MembershipBadgeQQGreenDiamondLuxury4" "$ASSETS/MembershipBadgeQQGreenDiamondLuxury4.imageset/MembershipBadgeQQGreenDiamondLuxury4.png" "91db2a7bad43dd939f2b0851df0341cd33ab29a063134ce4e19eb3ff59389ae4"
decode "MembershipBadgeQQGreenDiamondLuxury5" "$ASSETS/MembershipBadgeQQGreenDiamondLuxury5.imageset/MembershipBadgeQQGreenDiamondLuxury5.png" "ac0ab7aa6caf923ac11b3205ec9dd2c16bb2b5e7907e1719808f44a000418f21"
decode "MembershipBadgeQQGreenDiamondLuxury6" "$ASSETS/MembershipBadgeQQGreenDiamondLuxury6.imageset/MembershipBadgeQQGreenDiamondLuxury6.png" "dae45a47d77943438d85ad5eccf66b8babc5db899a743a5f9cd852136c9723ef"
decode "MembershipBadgeQQGreenDiamondLuxury7" "$ASSETS/MembershipBadgeQQGreenDiamondLuxury7.imageset/MembershipBadgeQQGreenDiamondLuxury7.png" "e73476856397584c3f036be030e55c275e46292614882ad079ea8c9f442fbb38"
decode "MembershipBadgeQQGreenDiamondLuxury8" "$ASSETS/MembershipBadgeQQGreenDiamondLuxury8.imageset/MembershipBadgeQQGreenDiamondLuxury8.png" "28619181e55cb2bad0c876c01e1c00458148b0c995c75710ac689d2decc6d560"
decode "MembershipBadgeQQGreenDiamondLuxury9" "$ASSETS/MembershipBadgeQQGreenDiamondLuxury9.imageset/MembershipBadgeQQGreenDiamondLuxury9.png" "976de5274e77566d2ef879ef613d36abf630b6aad7e9f4a0dc8230caaa319009"
decode "MembershipBadgeQQLuxuryPaidMusicPack1" "$ASSETS/MembershipBadgeQQLuxuryPaidMusicPack1.imageset/MembershipBadgeQQLuxuryPaidMusicPack1.png" "429743bb1acfe8cc35c2a3beaeb48f43cc4af5c1ac5d0e03cdee957d15bbbe9f"
decode "MembershipBadgeQQLuxuryPaidMusicPack2" "$ASSETS/MembershipBadgeQQLuxuryPaidMusicPack2.imageset/MembershipBadgeQQLuxuryPaidMusicPack2.png" "85c5df6e1e32b3b447c11ae36a5a7dad2f4966c8b5c24a9c602681a04b5b7031"
decode "MembershipBadgeQQLuxuryPaidMusicPack3" "$ASSETS/MembershipBadgeQQLuxuryPaidMusicPack3.imageset/MembershipBadgeQQLuxuryPaidMusicPack3.png" "4af1204265832db423a4b23fc1f4d1c3dc86052247fdba97df3c37bfae198c55"
decode "MembershipBadgeQQLuxuryPaidMusicPack4" "$ASSETS/MembershipBadgeQQLuxuryPaidMusicPack4.imageset/MembershipBadgeQQLuxuryPaidMusicPack4.png" "423c49c715a0ea9f690e299d3acb8960890b4bf26a5941f066803c78736b02a7"
decode "MembershipBadgeQQLuxuryPaidMusicPack5" "$ASSETS/MembershipBadgeQQLuxuryPaidMusicPack5.imageset/MembershipBadgeQQLuxuryPaidMusicPack5.png" "6a73fd1f999fca9619e8f91b516b5a544213f24ce0fc2d05627b72e48644c4c5"
decode "MembershipBadgeQQLuxuryPaidMusicPack6" "$ASSETS/MembershipBadgeQQLuxuryPaidMusicPack6.imageset/MembershipBadgeQQLuxuryPaidMusicPack6.png" "b3c6379f3304b073caeb355a4aea00e5acdaa078e88e4b8b2089005b54f6eb4c"
decode "MembershipBadgeQQLuxuryPaidMusicPack7" "$ASSETS/MembershipBadgeQQLuxuryPaidMusicPack7.imageset/MembershipBadgeQQLuxuryPaidMusicPack7.png" "508d7ccb49e2a8eda6e6ab21596fa685f4b7120c96df0f9ec9175f35dd8455d5"
decode "MembershipBadgeQQLuxuryPaidMusicPack8" "$ASSETS/MembershipBadgeQQLuxuryPaidMusicPack8.imageset/MembershipBadgeQQLuxuryPaidMusicPack8.png" "77f27ced1f0814947c93a24a92de4adbef80ca6f5a900f4927e44c903b37800c"
decode "MembershipBadgeQQPaidMusicPack1" "$ASSETS/MembershipBadgeQQPaidMusicPack1.imageset/MembershipBadgeQQPaidMusicPack1.png" "4b33a97692fb54bca8ec64537fa9ad036ff3c14ee08bcb065d17ab61512224e3"
decode "MembershipBadgeQQPaidMusicPack2" "$ASSETS/MembershipBadgeQQPaidMusicPack2.imageset/MembershipBadgeQQPaidMusicPack2.png" "2e5d89698dd9e55bf8ea5e487d60d1d48fcb2d9b46ab4c72fb15640afe1a1678"
decode "MembershipBadgeQQPaidMusicPack3" "$ASSETS/MembershipBadgeQQPaidMusicPack3.imageset/MembershipBadgeQQPaidMusicPack3.png" "6d5d911fef926f0bbd07e95cae5b9cd0b5bf2a759620ffe608fe5b89e084de35"
decode "MembershipBadgeQQPaidMusicPack4" "$ASSETS/MembershipBadgeQQPaidMusicPack4.imageset/MembershipBadgeQQPaidMusicPack4.png" "e0b67fe4cb4e186c8c497532a68b97e4ae5c206127ccc3910d4e2d3fc9ed30ff"
decode "MembershipBadgeQQPaidMusicPack5" "$ASSETS/MembershipBadgeQQPaidMusicPack5.imageset/MembershipBadgeQQPaidMusicPack5.png" "49984a57a45b5b80cb34e56879ffed5901b86b2d59d5aa1d6d5a372af9489324"
decode "MembershipBadgeQQPaidMusicPack6" "$ASSETS/MembershipBadgeQQPaidMusicPack6.imageset/MembershipBadgeQQPaidMusicPack6.png" "4537712d79111d0901dc2eca7803ee1d9a779d87b926f9a83e20dd3773a4e455"
decode "MembershipBadgeQQPaidMusicPack7" "$ASSETS/MembershipBadgeQQPaidMusicPack7.imageset/MembershipBadgeQQPaidMusicPack7.png" "6966e4482eecf340446301b10623ba119e231289e24ca965a5ffc77df4ea9af7"
decode "MembershipBadgeQQPaidMusicPack8" "$ASSETS/MembershipBadgeQQPaidMusicPack8.imageset/MembershipBadgeQQPaidMusicPack8.png" "224039ba3aecf8ac1fa53d8b804920e075e6fbcab7b8421e0fea59f4e350716c"
decode "MembershipBadgeQQSuper1" "$ASSETS/MembershipBadgeQQSuper1.imageset/MembershipBadgeQQSuper1.png" "6e9763350a7d4cb3b12ccc51cd287650745735e1bfe15b651aca907cfdd4127b"
decode "MembershipBadgeQQSuper2" "$ASSETS/MembershipBadgeQQSuper2.imageset/MembershipBadgeQQSuper2.png" "eedcd5ce429698feff426f2c2fc8daa5a5500d4135fc5b435c3c2b5876178a13"
decode "MembershipBadgeQQSuper3" "$ASSETS/MembershipBadgeQQSuper3.imageset/MembershipBadgeQQSuper3.png" "0cf113e52ef527858236e10bd88d7934b690c5273a45f520ba3fc6aed7430ac3"
decode "MembershipBadgeQQSuper4" "$ASSETS/MembershipBadgeQQSuper4.imageset/MembershipBadgeQQSuper4.png" "1c5ed2a8307fbe725a2d9443b8e9e77c6e299d82f5e05f813b3d6c7558f650f8"
decode "MembershipBadgeQQSuper5" "$ASSETS/MembershipBadgeQQSuper5.imageset/MembershipBadgeQQSuper5.png" "7d3dcaf00212c01aaaad7f89a0942d0728d74f6b99112e6baa34fe68b46a687b"
decode "MembershipBadgeQQSuper6" "$ASSETS/MembershipBadgeQQSuper6.imageset/MembershipBadgeQQSuper6.png" "e7a48637961712602d864a22b6d2d32e5867e447e79b6e965935817937b16314"
decode "MembershipBadgeQQSuper7" "$ASSETS/MembershipBadgeQQSuper7.imageset/MembershipBadgeQQSuper7.png" "c8a5b0094adcc422d7b3adb79155f263a29ada5c6b12d17741983505445e338c"
decode "MembershipBadgeQQSuper8" "$ASSETS/MembershipBadgeQQSuper8.imageset/MembershipBadgeQQSuper8.png" "cd61982be5ab0a19585b62861f4ade4f39aaf01ae4ff8e9528169b4975a8d835"
decode "MembershipBadgeQQSuper9" "$ASSETS/MembershipBadgeQQSuper9.imageset/MembershipBadgeQQSuper9.png" "19d873e91b00f3d02868117b839db09893abb57d5f8f04df639fd0ac862b3a16"
decode "MembershipBadgeWySVIP1" "$ASSETS/MembershipBadgeWySVIP1.imageset/MembershipBadgeWySVIP1.png" "641bf28a476ef54b3e0918e1811903c3c15c63615c48b9d9aa7222f8beb8f3bc"
decode "MembershipBadgeWySVIP2" "$ASSETS/MembershipBadgeWySVIP2.imageset/MembershipBadgeWySVIP2.png" "e5d21a7da4a3c268b279256c98e6ba9ed9d430a5162d1a345099e56ba506fff0"
decode "MembershipBadgeWySVIP3" "$ASSETS/MembershipBadgeWySVIP3.imageset/MembershipBadgeWySVIP3.png" "da54b7c840f333174d4545c4608633558a1bdf8206874f4fdaecb5f5418e807c"
decode "MembershipBadgeWySVIP4" "$ASSETS/MembershipBadgeWySVIP4.imageset/MembershipBadgeWySVIP4.png" "de2743722e45dbac5ca2b81a6e6a77329405a0eef5281696e4f56274f09164c9"
decode "MembershipBadgeWySVIP5" "$ASSETS/MembershipBadgeWySVIP5.imageset/MembershipBadgeWySVIP5.png" "84e78ff76d6e0495ff2de6dc6dd7c8f5826c4a413cf8c61dd76fa4f117dfe6e3"
decode "MembershipBadgeWySVIP6" "$ASSETS/MembershipBadgeWySVIP6.imageset/MembershipBadgeWySVIP6.png" "e2f04e23b7603ea4afc9b4552810f9100385635666d4ed8af488f504f248c7df"
decode "MembershipBadgeWySVIP7" "$ASSETS/MembershipBadgeWySVIP7.imageset/MembershipBadgeWySVIP7.png" "9d4844085c8a0d4a16a4269d1fd30e780182c5de3372259ae1f744609cb50dbd"
decode "MembershipBadgeWyVIP1" "$ASSETS/MembershipBadgeWyVIP1.imageset/MembershipBadgeWyVIP1.png" "83374e19c820b3786f904d7f3349ace5eee94e004b504cff082e57cb5a745d8a"
decode "MembershipBadgeWyVIP2" "$ASSETS/MembershipBadgeWyVIP2.imageset/MembershipBadgeWyVIP2.png" "db96c98ca63b265aae8d2025b65b69461036b70e562b01b3cb55e4dcdb563129"
decode "MembershipBadgeWyVIP3" "$ASSETS/MembershipBadgeWyVIP3.imageset/MembershipBadgeWyVIP3.png" "07b8d16fc395084c51d4b9ff7c82cb4da081e98d393dbcbf2c71cf8acd0e5325"
decode "MembershipBadgeWyVIP4" "$ASSETS/MembershipBadgeWyVIP4.imageset/MembershipBadgeWyVIP4.png" "f8be1bbc96fd53d80521e9cc96dd648922806bbfc03ec80d0eab31106c649783"
decode "MembershipBadgeWyVIP5" "$ASSETS/MembershipBadgeWyVIP5.imageset/MembershipBadgeWyVIP5.png" "6e43c8f780bc3dfdae1d87220a591726204978e3a9f49c42f1d4b7f20aad8b59"
decode "MembershipBadgeWyVIP6" "$ASSETS/MembershipBadgeWyVIP6.imageset/MembershipBadgeWyVIP6.png" "ad745a4ea69416e5808ae85742d83370eab8bbf540cca1ff1578bfe7a85ed660"
decode "MembershipBadgeWyVIP7" "$ASSETS/MembershipBadgeWyVIP7.imageset/MembershipBadgeWyVIP7.png" "a4f924fba3788cbc78b6935a9cf4082d30efde3166821ee91db8414bc58f1ec2"

# macOS Icon Composer bundle layer (build-app.sh).
decode "AppIcon" "$ICON_COMPOSER/AppIcon.png" "ee9f029b1b224ae73494422587ddfcb5648f33b9b394e87354ffa229431fe64d"
