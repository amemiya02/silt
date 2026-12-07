#!/bin/zsh
# Regenerates docs/assets/icon.png and every AppIcon.appiconset size from scripts/render-icon.swift.
set -euo pipefail
cd "$(dirname "$0")/.."
SET=App/Resources/Assets.xcassets/AppIcon.appiconset
swift scripts/render-icon.swift docs/assets/icon.png
images=()
for pt in 16 32 128 256 512; do
  for scale in 1 2; do
    px=$((pt * scale)); name="icon_${pt}x${pt}@${scale}x.png"
    sips -z $px $px docs/assets/icon.png --out "$SET/$name" >/dev/null
    images+=("    { \"idiom\" : \"mac\", \"scale\" : \"${scale}x\", \"size\" : \"${pt}x${pt}\", \"filename\" : \"$name\" }")
  done
done
{ echo '{\n  "images" : ['; print -l -- "${(j:,\n:)images}"; echo '  ],\n  "info" : { "author" : "xcode", "version" : 1 }\n}'; } > "$SET/Contents.json"
echo "updated $SET"
