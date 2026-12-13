#!/bin/zsh
# Regenerates docs/assets/icon.png, AppIcon.appiconset, and MenuBarIcon template imagesets
# from scripts/render-icon.swift.
set -euo pipefail
cd "$(dirname "$0")/.."
ASSETS=App/Resources/Assets.xcassets
SET="$ASSETS/AppIcon.appiconset"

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

# Regenerate macOS Menu Bar template icons (normal + low-space alert) at 1x/2x/3x (18/36/54 px).
for pair in "MenuBarIcon:--menubar" "MenuBarIconAlert:--menubar-alert"; do
  name="${pair%%:*}"
  flag="${pair##*:}"
  dir="$ASSETS/${name}.imageset"
  mkdir -p "$dir"
  swift scripts/render-icon.swift "$flag" "$dir/${name}.png" 18
  swift scripts/render-icon.swift "$flag" "$dir/${name}@2x.png" 36
  swift scripts/render-icon.swift "$flag" "$dir/${name}@3x.png" 54
  cat > "$dir/Contents.json" <<EOF
{
  "images" : [
    {
      "filename" : "${name}.png",
      "idiom" : "mac",
      "scale" : "1x"
    },
    {
      "filename" : "${name}@2x.png",
      "idiom" : "mac",
      "scale" : "2x"
    },
    {
      "filename" : "${name}@3x.png",
      "idiom" : "mac",
      "scale" : "3x"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  },
  "properties" : {
    "template-rendering-intent" : "template"
  }
}
EOF
  echo "updated $dir"
done

# Keep docs/brand/macos/ in sync when present.
if [ -d docs/brand/macos ]; then
  cp docs/assets/icon.png docs/brand/macos/silt-macos-appicon-1024.png
  cp "$ASSETS/MenuBarIcon.imageset/MenuBarIcon.png" docs/brand/macos/silt-menubar-template.png
  cp "$ASSETS/MenuBarIcon.imageset/MenuBarIcon@2x.png" docs/brand/macos/silt-menubar-template@2x.png
  cp "$ASSETS/MenuBarIcon.imageset/MenuBarIcon@3x.png" docs/brand/macos/silt-menubar-template@3x.png
fi
