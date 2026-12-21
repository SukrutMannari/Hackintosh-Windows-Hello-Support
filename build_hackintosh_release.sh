#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DIR"

VERSION="2.3"
OUT_NAME="Glance-Hackintosh-IR-v${VERSION}-Intel"
STAGE_DIR="$DIR/dist_hackintosh"
BUNDLE_DIR="$STAGE_DIR/$OUT_NAME"
RELEASES_DIR="$DIR/releases"

echo "=== Building Clean Shareable Hackintosh Release ($OUT_NAME) ==="

# 1. Build clean ad-hoc signed x86_64 Glance.app (zero personal signing cert, zero personal templates)
BUILD_FLAGS="--adhoc"
if [ ! -f "$DIR/build_direct/glance" ] || [[ " $* " == *" --recompile "* ]]; then
    BUILD_FLAGS="--recompile --adhoc"
fi
bash "$DIR/build_glance_direct.sh" $BUILD_FLAGS

# 2. Prepare clean staging directory
rm -rf "$STAGE_DIR"
mkdir -p "$BUNDLE_DIR" "$RELEASES_DIR"

ditto "$DIR/build_direct/Glance.app" "$BUNDLE_DIR/Glance.app"

# Extra safety guarantee: never ship any personal templates or local configs inside release bundle
rm -rf "$BUNDLE_DIR/Glance.app/Contents/Resources/MacFaceID/templates/"*
rm -f "$BUNDLE_DIR/Glance.app/Contents/Resources/MacFaceID/config.json" \
      "$BUNDLE_DIR/Glance.app/Contents/Resources/MacFaceID/ir_device.json"

# Re-sign cleanly ad-hoc with stable identifier requirement after verifying empty templates
if [ -x "$BUNDLE_DIR/Glance.app/Contents/Resources/MacFaceID/ir_capture" ]; then
    codesign --force -s - "$BUNDLE_DIR/Glance.app/Contents/Resources/MacFaceID/ir_capture"
fi
codesign --force -s - \
    --entitlements "$DIR/camera.entitlements" \
    -r='designated => identifier "com.sukrutmannari.glance"' \
    "$BUNDLE_DIR/Glance.app"
codesign --verify --strict "$BUNDLE_DIR/Glance.app"

# 3. Copy documentation & LICENSE
if [ -f "$DIR/README.md" ]; then
    cp "$DIR/README.md" "$BUNDLE_DIR/README-HACKINTOSH.md"
elif [ -f "$DIR/HACKINTOSH_IR.md" ]; then
    cp "$DIR/HACKINTOSH_IR.md" "$BUNDLE_DIR/README-HACKINTOSH.md"
fi
cp "$DIR/LICENSE" "$BUNDLE_DIR/LICENSE"
cp "$DIR/CONTRIBUTORS.md" "$BUNDLE_DIR/CONTRIBUTORS.md" 2>/dev/null || true

# 4. Create standalone double-clickable Check-USB-IR-Sensor.command
cat << 'EOF' > "$BUNDLE_DIR/Check-USB-IR-Sensor.command"
#!/usr/bin/env bash
set -e

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IR_BIN=""

for cand in \
    "$HERE/Glance.app/Contents/Resources/MacFaceID/ir_capture" \
    "/Applications/Glance.app/Contents/Resources/MacFaceID/ir_capture" \
    "$HOME/.macfaceid/ir_capture"; do
    if [ -x "$cand" ]; then
        IR_BIN="$cand"
        break
    fi
done

echo "============================================================"
echo "      Glance On-Device USB Windows Hello IR Checker"
echo "============================================================"
echo ""

if [ -z "$IR_BIN" ]; then
    echo "ERROR: Could not locate ir_capture helper."
    echo "Make sure Glance.app is in this folder or /Applications/Glance.app."
    read -r -p "Press Return to close..." _
    exit 1
fi

echo "Running: $IR_BIN --scan"
echo ""
"$IR_BIN" --scan || true
echo ""
echo "--- Connected USB Camera Nodes (IOUSB) ---"
ioreg -p IOUSB -w0 | grep -iE "Webcam|Camera|IR|Realtek|Chicony|Sunplus|Sonix|Bison|LiteOn|Logitech|Brio" || true
echo ""
echo "Tip: Inside Glance -> Settings -> Camera you can also click 'Scan USB'"
echo "     to pick a specific sensor or copy diagnostics."
read -r -p "Press Return to close..." _
EOF
chmod +x "$BUNDLE_DIR/Check-USB-IR-Sensor.command"

# 5. Create standalone double-clickable Install-PAM-Sudo.command
cat << 'EOF' > "$BUNDLE_DIR/Install-PAM-Sudo.command"
#!/usr/bin/env bash
set -e

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAM_SCRIPT=""

for cand in \
    "/Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_pam.sh" \
    "$HERE/Glance.app/Contents/Resources/MacFaceID/pam/install_pam.sh"; do
    if [ -f "$cand" ]; then
        PAM_SCRIPT="$cand"
        break
    fi
done

if [ -z "$PAM_SCRIPT" ]; then
    echo "ERROR: Could not find Glance PAM installer script."
    echo "Move Glance.app to /Applications first, then re-run."
    read -r -p "Press Return to close..." _
    exit 1
fi

echo "Installing Glance PAM sudo module (sudo password required once)..."
sudo bash "$PAM_SCRIPT"
echo ""
read -r -p "Press Return to close..." _
EOF
chmod +x "$BUNDLE_DIR/Install-PAM-Sudo.command"

# Clean macOS metadata before archiving
find "$BUNDLE_DIR" -name ".DS_Store" -delete

# 6. Build ZIP archive
ZIP_OUT="$RELEASES_DIR/${OUT_NAME}.zip"
rm -f "$ZIP_OUT"
(cd "$STAGE_DIR" && ditto -c -k --sequesterRsrc --keepParent "$OUT_NAME" "$ZIP_OUT")

# 7. Build DMG (with /Applications symlink for drag-and-drop)
DMG_SRC="$STAGE_DIR/dmg_root"
mkdir -p "$DMG_SRC"
cp -R "$BUNDLE_DIR/"* "$DMG_SRC/"
ln -s /Applications "$DMG_SRC/Applications"
DMG_OUT="$RELEASES_DIR/${OUT_NAME}.dmg"
rm -f "$DMG_OUT"
hdiutil create \
    -volname "Glance Hackintosh IR v${VERSION}" \
    -srcfolder "$DMG_SRC" \
    -ov -format UDZO -imagekey zlib-level=6 \
    "$DMG_OUT" < /dev/null

# 8. Checksums
(cd "$RELEASES_DIR" && shasum -a 256 "${OUT_NAME}.zip" "${OUT_NAME}.dmg" > checksums.txt)

rm -rf "$STAGE_DIR"

echo ""
echo "=== Clean Hackintosh Release Packaged ==="
ls -lh "$RELEASES_DIR"
cat "$RELEASES_DIR/checksums.txt"
