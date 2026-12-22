#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DIR"

VERSION="2.5.0"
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
if [ -x "$BUNDLE_DIR/Glance.app/Contents/Resources/MacFaceID/cvfp_tool" ]; then
    codesign --force -s - "$BUNDLE_DIR/Glance.app/Contents/Resources/MacFaceID/cvfp_tool"
fi
if [ -f "$BUNDLE_DIR/Glance.app/Contents/Resources/MacFaceID/libfprint-2.2.dylib" ]; then
    codesign --force -s - "$BUNDLE_DIR/Glance.app/Contents/Resources/MacFaceID/libfprint-2.2.dylib"
fi
if [ -x "$BUNDLE_DIR/Glance.app/Contents/Resources/MacFaceID/fp_tool" ]; then
    codesign --force -s - "$BUNDLE_DIR/Glance.app/Contents/Resources/MacFaceID/fp_tool"
fi
codesign --force -s - \
    --entitlements "$DIR/camera.entitlements" \
    -r='designated => identifier "com.sukrutmannari.glance"' \
    "$BUNDLE_DIR/Glance.app"
codesign --verify --strict "$BUNDLE_DIR/Glance.app"

# 3. Copy documentation & LICENSE
cp "$DIR/HACKINTOSH_IR.md" "$BUNDLE_DIR/README-HACKINTOSH.md"
cp "$DIR/LICENSE" "$BUNDLE_DIR/LICENSE"
cp "$DIR/MacFaceID/fp_vendor/LGPL-2.1-NOTICE.txt" "$BUNDLE_DIR/LGPL-2.1-NOTICE.txt" 2>/dev/null || true

# 4. Create standalone double-clickable Check-USB-IR-Sensor.command (checks IR Camera + CV3 & libfprint Fingerprint readers)
cat << 'EOF' > "$BUNDLE_DIR/Check-USB-IR-Sensor.command"
#!/usr/bin/env bash
set -e

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IR_BIN=""
CVFP_BIN=""
FP_BIN=""

for cand in \
    "$HERE/Glance.app/Contents/Resources/MacFaceID/ir_capture" \
    "/Applications/Glance.app/Contents/Resources/MacFaceID/ir_capture" \
    "$HOME/.macfaceid/ir_capture"; do
    if [ -x "$cand" ]; then
        IR_BIN="$cand"
        break
    fi
done

for cand in \
    "$HERE/Glance.app/Contents/Resources/MacFaceID/cvfp_tool" \
    "/Applications/Glance.app/Contents/Resources/MacFaceID/cvfp_tool" \
    "/usr/local/libexec/glance/cvfp_tool"; do
    if [ -x "$cand" ]; then
        CVFP_BIN="$cand"
        break
    fi
done

for cand in \
    "$HERE/Glance.app/Contents/Resources/MacFaceID/fp_tool" \
    "/Applications/Glance.app/Contents/Resources/MacFaceID/fp_tool" \
    "/usr/local/libexec/glance/fp_tool"; do
    if [ -x "$cand" ]; then
        FP_BIN="$cand"
        break
    fi
done

echo "============================================================"
echo "   Glance On-Device USB IR & Fingerprint Sensor Checker"
echo "============================================================"
echo ""

if [ -n "$IR_BIN" ]; then
    echo ">>> Checking Windows Hello IR UVC Cameras ($IR_BIN --scan)"
    "$IR_BIN" --scan || true
    echo ""
fi

if [ -n "$CVFP_BIN" ]; then
    echo ">>> Checking ControlVault 3/3+ Sensors ($CVFP_BIN scan)"
    "$CVFP_BIN" scan || true
    echo ""
fi

if [ -n "$FP_BIN" ]; then
    echo ">>> Checking libfprint Multi-Vendor USB Sensors ($FP_BIN scan)"
    "$FP_BIN" scan || true
    echo ""
fi

if [ -z "$IR_BIN" ] && [ -z "$CVFP_BIN" ] && [ -z "$FP_BIN" ]; then
    echo "ERROR: Could not locate ir_capture, cvfp_tool, or fp_tool inside Glance.app."
    read -r -p "Press Return to close..." _
    exit 1
fi

echo "--- Connected USB Camera & Biometric Nodes (IOUSB) ---"
ioreg -p IOUSB -w0 | grep -iE "Webcam|Camera|IR|Realtek|Chicony|Sunplus|Sonix|Bison|LiteOn|Logitech|Brio|ControlVault|Broadcom|584|586|58200|Synaptics|Goodix|Elan|Egis|Validity|AuthenTec|UPEK|FocalTech|Fingerprint|Biometric" || true
echo ""
echo "Tip: Inside Glance -> Settings -> Camera or Fingerprint you can run 'Scan USB'."
read -r -p "Press Return to close..." _
EOF
chmod +x "$BUNDLE_DIR/Check-USB-IR-Sensor.command"

# 5. Create standalone double-clickable Install-PAM-Sudo.command
cat << 'EOF' > "$BUNDLE_DIR/Install-PAM-Sudo.command"
#!/usr/bin/env bash
set -e

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_MACFACEID="/Applications/Glance.app/Contents/Resources/MacFaceID"
if [ ! -d "$APP_MACFACEID" ]; then
    APP_MACFACEID="$HERE/Glance.app/Contents/Resources/MacFaceID"
fi

if [ ! -d "$APP_MACFACEID/pam" ]; then
    echo "ERROR: Could not find Glance PAM installer scripts."
    echo "Move Glance.app to /Applications first, then re-run."
    read -r -p "Press Return to close..." _
    exit 1
fi

echo "============================================================"
echo "     Glance Biometric sudo PAM Installer (macOS)"
echo "============================================================"
echo "Choose what to enable for Terminal sudo (/etc/pam.d/sudo_local):"
echo "  1) Windows Hello IR / Face ID (pam_face.so)"
echo "  2) Touch ID Fingerprint — ControlVault 3 + libfprint (hardened pam_cvfp.so)"
echo "  3) Both Face ID and Touch ID Fingerprint"
echo ""
read -r -p "Selection [3]: " choice
choice="${choice:-3}"

case "$choice" in
  1)
    sudo bash "$APP_MACFACEID/pam/install_pam.sh"
    ;;
  2)
    sudo bash "$APP_MACFACEID/pam/install_cvfp_pam.sh"
    ;;
  3)
    sudo bash "$APP_MACFACEID/pam/install_pam.sh"
    sudo bash "$APP_MACFACEID/pam/install_cvfp_pam.sh"
    ;;
  *)
    echo "Invalid selection."
    exit 1
    ;;
esac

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
