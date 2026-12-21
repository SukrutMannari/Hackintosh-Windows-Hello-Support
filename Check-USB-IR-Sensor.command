#!/usr/bin/env bash
set -e

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IR_BIN=""

for cand in \
    "/Applications/Glance.app/Contents/Resources/MacFaceID/ir_capture" \
    "$HERE/Glance.app/Contents/Resources/MacFaceID/ir_capture" \
    "$HERE/MacFaceID/ir_capture" \
    "$HERE/build_direct/Glance.app/Contents/Resources/MacFaceID/ir_capture" \
    "$HOME/.macfaceid/ir_capture"; do
    if [ -x "$cand" ]; then
        IR_BIN="$cand"
        break
    fi
done

# If running from a fresh source checkout, compile MacFaceID/ir_capture on demand
if [ -z "$IR_BIN" ] && [ -f "$HERE/MacFaceID/ir_capture.c" ]; then
    LIBUSB_PREFIX=""
    for p in /usr/local/opt/libusb /opt/homebrew/opt/libusb; do
        if [ -f "$p/lib/libusb-1.0.a" ] && [ -d "$p/include/libusb-1.0" ]; then
            LIBUSB_PREFIX="$p"
            break
        fi
    done
    if [ -n "$LIBUSB_PREFIX" ] && command -v clang >/dev/null 2>&1; then
        echo "[+] Building static ir_capture helper from source..."
        clang -O2 -Wall -Wextra -arch x86_64 -I"$LIBUSB_PREFIX/include/libusb-1.0" \
            "$HERE/MacFaceID/ir_capture.c" \
            "$LIBUSB_PREFIX/lib/libusb-1.0.a" \
            -framework IOKit -framework CoreFoundation -framework Security -lobjc \
            -o "$HERE/MacFaceID/ir_capture"
        IR_BIN="$HERE/MacFaceID/ir_capture"
    fi
fi

echo "============================================================"
echo "      Hackintosh Windows Hello USB IR Sensor Checker"
echo "============================================================"
echo ""

if [ -z "$IR_BIN" ]; then
    echo "ERROR: Could not locate or build ir_capture."
    echo "Either install Glance.app to /Applications or install libusb ('brew install libusb')."
    [ -t 0 ] && read -r -p "Press Return to close..." _
    exit 1
fi

"$IR_BIN" --scan || true
echo ""
echo "--- Connected USB Camera Nodes (IOUSB) ---"
ioreg -p IOUSB -w0 | grep -iE "Webcam|Camera|IR|Realtek|Chicony|Sunplus|Sonix|Bison|LiteOn|Logitech|Brio" || true
echo ""
echo "Tip: Inside Glance -> Settings -> Camera you can also click 'Scan USB'"
echo "     to inspect interfaces visually or copy the diagnostic report."
[ -t 0 ] && read -r -p "Press Return to close..." _ || true
