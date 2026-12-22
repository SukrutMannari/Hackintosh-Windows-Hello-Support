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
    echo ">>> Checking Broadcom ControlVault 3/3+ Sensors ($CVFP_BIN scan)"
    "$CVFP_BIN" scan || true
    echo ""
fi

if [ -n "$FP_BIN" ]; then
    echo ">>> Checking Multi-Vendor USB Fingerprint Sensors ($FP_BIN scan)"
    "$FP_BIN" scan || true
    echo ""
fi

if [ -z "$IR_BIN" ] && [ -z "$CVFP_BIN" ] && [ -z "$FP_BIN" ]; then
    echo "ERROR: Could not locate ir_capture, cvfp_tool, or fp_tool inside Glance.app."
    read -r -p "Press Return to close..." _
    exit 1
fi

echo "--- Connected USB Camera & Biometric Nodes (IOUSB) ---"
ioreg -p IOUSB -w0 | grep -iE "Webcam|Camera|IR|Realtek|Chicony|Sunplus|Sonix|Bison|LiteOn|Logitech|Brio|ControlVault|Broadcom|584|586|58200|Synaptics|Goodix|Elan|Egis|Validity|Focal|UPEK|AuthenTec|Fingerprint|Biometric" || true
echo ""
echo "Tip: Inside Glance -> Settings -> Camera or Fingerprint you can run 'Scan USB'."
read -r -p "Press Return to close..." _
