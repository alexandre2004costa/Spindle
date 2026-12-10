#!/bin/zsh
# Builds a universal (Apple silicon + Intel) Spindle.app and packs it into dist/Spindle.dmg for sharing.
set -e
cd "$(dirname "$0")"

swift build -c release --arch arm64 --arch x86_64
BIN=.build/out/Products/Release/Spindle

STAGE=dist/stage
APP=$STAGE/Spindle.app
rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Spindle"
cp Support/Info.plist "$APP/Contents/Info.plist"
[ -f Support/AppIcon.icns ] && cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R Support/Footage "$APP/Contents/Resources/Footage"
# Ad-hoc signature (no paid Apple Developer ID), so friends must approve it once on first open.
codesign --force --deep --sign - "$APP"

ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/How to open Spindle.txt" <<'EOF'
Spindle: a vinyl turntable for whatever you're playing (Apple Music, Spotify, ...)
Needs macOS 14 (Sonoma) or newer. Works on Apple silicon and Intel Macs.

1. Drag Spindle into the Applications folder.
2. Open Spindle from Applications. macOS will say it can't verify the developer.
   Click "Done" (not "Move to Trash").
3. Open System Settings > Privacy & Security, scroll down, and click "Open Anyway"
   next to the Spindle message. Confirm with your password.
   (Only needed the first time.)

Spindle lives in the menu bar (record icon). Allow it to control Music / Spotify
when asked, so it can show what's playing.
Rooms:          menu bar > Scene (real fireplace / rainy window videos, 3D rooms,
                or your own photo or video)
Camera angle:   menu bar > Camera (Wide / Medium / Close-up, Front / Above / Side)
                or drag in the room to turn the camera, scroll to zoom
                (in wallpaper mode: Camera > Adjust Camera... first)
                Camera > Reset Camera goes back to the original view
Atmosphere:     menu bar > Atmosphere: React to Music (fire + level lights follow the
                music), Follow Time of Day, Match Real Weather (rainy room when it rains)
Blur & effects: menu bar > Quality (blur, glow, film grain, battery saver)
As your wallpaper:      menu bar > Window > Wallpaper (Full Screen, Behind Icons)
In the room: buttons on the turntable change songs, clicking the record plays/pauses,
and the knob on the right sets the volume (click its sides, drag, or scroll over it).
Tip: in wallpaper mode, set System Settings > Desktop & Dock >
"Click wallpaper to reveal desktop" to "Only in Stage Manager" so the
turntable buttons work on every click.
EOF

hdiutil create -volname "Spindle" -srcfolder "$STAGE" -ov -format UDZO dist/Spindle.dmg >/dev/null
rm -rf "$STAGE"
echo "Created dist/Spindle.dmg"
