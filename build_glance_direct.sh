#!/bin/bash
set -e

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DIR"

APP_OUT="$DIR/build_direct/Glance.app"
RESOURCES_SRC="$DIR/v1.3_precompiled_resources"
SDK_PATH="$(xcrun --show-sdk-path 2>/dev/null || echo "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk")"

echo "=== Building Glance-V2 (Glance 1.3 + MacFaceID) without Xcode ==="

RECOMPILE=0
ADHOC_SIGN=0
for arg in "$@"; do
    case "$arg" in
        --recompile) RECOMPILE=1 ;;
        --adhoc) ADHOC_SIGN=1 ;;
    esac
done

mkdir -p "$DIR/build_direct"

# 1. Compile Swift binary if requested or missing
if [ ! -f "$DIR/build_direct/glance" ] || [ "$RECOMPILE" = "1" ]; then
    echo "[+] Compiling Glance Swift sources..."
    SWIFT_FILES=()
    while IFS= read -r f; do
        SWIFT_FILES+=("$f")
    done < <(find "$DIR/glance" -name '*.swift' | sort)

    /usr/bin/swiftc \
        -O \
        -whole-module-optimization \
        -num-threads 4 \
        -swift-version 5 \
        -default-isolation MainActor \
        -enable-upcoming-feature NonisolatedNonsendingByDefault \
        -enable-upcoming-feature InferIsolatedConformances \
        -target x86_64-apple-macosx15.0 \
        -sdk "$SDK_PATH" \
        -parse-as-library \
        -module-name glance \
        -o "$DIR/build_direct/glance" \
        "${SWIFT_FILES[@]}"
fi

echo "[+] Assembling Glance.app bundle..."
rm -rf "$APP_OUT"
mkdir -p "$APP_OUT/Contents/MacOS"
mkdir -p "$APP_OUT/Contents/Resources"

cp "$DIR/build_direct/glance" "$APP_OUT/Contents/MacOS/glance"
chmod +x "$APP_OUT/Contents/MacOS/glance"
strip -x "$APP_OUT/Contents/MacOS/glance" 2>/dev/null || true

cp "$DIR/glance/Info.plist" "$APP_OUT/Contents/Info.plist"
printf "APPL????" > "$APP_OUT/Contents/PkgInfo"

# 2. Copy precompiled v1.3 UI/Media/CoreML assets
if [ -d "$RESOURCES_SRC" ]; then
    echo "[+] Embedding v1.3 precompiled assets (Assets.car, GlanceIcon.icns, ArcFace.mlmodelc, animations, sound)..."
    cp -R "$RESOURCES_SRC/"* "$APP_OUT/Contents/Resources/"
else
    echo "[!] Warning: $RESOURCES_SRC not found; copying raw mp4/wav/icns fallback..."
    cp -R "$DIR/glance/Resources/"* "$APP_OUT/Contents/Resources/" 2>/dev/null || true
fi

# Build static Windows Hello IR capture helper & ControlVault 3 helper if source changed or binary missing
LIBUSB_PREFIX=""
for p in /usr/local/opt/libusb /opt/homebrew/opt/libusb; do
    if [ -f "$p/lib/libusb-1.0.a" ] && [ -d "$p/include/libusb-1.0" ]; then
        LIBUSB_PREFIX="$p"
        break
    fi
done

OPENSSL_PREFIX=""
for p in /usr/local/opt/openssl@3 /opt/homebrew/opt/openssl@3; do
    if [ -f "$p/lib/libcrypto.a" ] && [ -d "$p/include/openssl" ]; then
        OPENSSL_PREFIX="$p"
        break
    fi
done

if [ -f "$DIR/MacFaceID/ir_capture.c" ]; then
    if [ ! -x "$DIR/MacFaceID/ir_capture" ] || [ "$DIR/MacFaceID/ir_capture.c" -nt "$DIR/MacFaceID/ir_capture" ]; then
        if [ -n "$LIBUSB_PREFIX" ]; then
            echo "[+] Building static Windows Hello IR capture helper..."
            clang -O2 -Wall -Wextra -arch x86_64 -I"$LIBUSB_PREFIX/include/libusb-1.0" \
                "$DIR/MacFaceID/ir_capture.c" \
                "$LIBUSB_PREFIX/lib/libusb-1.0.a" \
                -framework IOKit -framework CoreFoundation -framework Security -lobjc \
                -o "$DIR/MacFaceID/ir_capture"
        fi
    fi
fi

if [ -f "$DIR/MacFaceID/cvfp_tool.c" ]; then
    if [ ! -x "$DIR/MacFaceID/cvfp_tool" ] || [ "$DIR/MacFaceID/cvfp_tool.c" -nt "$DIR/MacFaceID/cvfp_tool" ]; then
        if [ -n "$LIBUSB_PREFIX" ] && [ -n "$OPENSSL_PREFIX" ]; then
            echo "[+] Building static ControlVault 3 fingerprint helper..."
            clang -O2 -Wall -Wextra -Werror -arch x86_64 \
                -I"$LIBUSB_PREFIX/include/libusb-1.0" \
                -I"$OPENSSL_PREFIX/include" \
                "$DIR/MacFaceID/cvfp_tool.c" \
                "$LIBUSB_PREFIX/lib/libusb-1.0.a" \
                "$OPENSSL_PREFIX/lib/libcrypto.a" \
                -framework IOKit -framework CoreFoundation -framework Security -lobjc \
                -o "$DIR/MacFaceID/cvfp_tool"
        fi
    fi
fi

if [ -f "$DIR/MacFaceID/fp_tool.c" ] && [ -f "$DIR/MacFaceID/fp_vendor/lib/libfprint-2.2.dylib" ]; then
    cp "$DIR/MacFaceID/fp_vendor/lib/libfprint-2.2.dylib" "$DIR/MacFaceID/libfprint-2.2.dylib"
    if [ ! -x "$DIR/MacFaceID/fp_tool" ] || [ "$DIR/MacFaceID/fp_tool.c" -nt "$DIR/MacFaceID/fp_tool" ] || [ "$DIR/MacFaceID/libfprint-2.2.dylib" -nt "$DIR/MacFaceID/fp_tool" ]; then
        echo "[+] Building multi-vendor libfprint Touch ID helper..."
        V="$DIR/MacFaceID/fp_vendor"
        clang -O2 -Wall -Wextra -Werror -arch x86_64 -mmacosx-version-min=15.0 \
            -I"$V/include/libfprint-2" -I"$V/include/gio-unix-2.0" -I"$V/include/gusb-1" \
            -I"$V/include/json-glib-1.0" -I"$V/include" -I"$V/include/glib-2.0" -I"$V/lib/glib-2.0/include" \
            -DG_INTL_STATIC_COMPILATION -DPCRE2_STATIC \
            "$DIR/MacFaceID/fp_tool.c" \
            "$DIR/MacFaceID/libfprint-2.2.dylib" \
            -Wl,-rpath,@loader_path \
            -o "$DIR/MacFaceID/fp_tool"
    fi
fi

# 3. Embed MacFaceID engine (scripts, models, standalone x86_64 Python)
echo "[+] Embedding MacFaceID engine (YuNet + SFace + standalone Python)..."
MACFACEID_DEST="$APP_OUT/Contents/Resources/MacFaceID"
mkdir -p "$MACFACEID_DEST/models" "$MACFACEID_DEST/templates" "$MACFACEID_DEST/pam"
cp "$DIR/MacFaceID/enroll_face.py" "$MACFACEID_DEST/"
cp "$DIR/MacFaceID/verify_face.py" "$MACFACEID_DEST/"
cp "$DIR/MacFaceID/verify_worker.py" "$MACFACEID_DEST/"
cp "$DIR/MacFaceID/face_verify_core.py" "$MACFACEID_DEST/"
cp "$DIR/MacFaceID/face_profiles.py" "$MACFACEID_DEST/"
cp "$DIR/MacFaceID/ir_camera.py" "$MACFACEID_DEST/"
cp "$DIR/MacFaceID/download_models.py" "$MACFACEID_DEST/"
cp "$DIR/MacFaceID/install.sh" "$MACFACEID_DEST/"
cp "$DIR/MacFaceID/requirements.txt" "$MACFACEID_DEST/"
cp "$DIR/MacFaceID/ir_capture.c" "$MACFACEID_DEST/" 2>/dev/null || true
cp "$DIR/MacFaceID/cvfp_tool.c" "$MACFACEID_DEST/" 2>/dev/null || true
cp "$DIR/MacFaceID/fp_tool.c" "$MACFACEID_DEST/" 2>/dev/null || true
cp "$DIR/MacFaceID/fp_vendor/LGPL-2.1-NOTICE.txt" "$MACFACEID_DEST/" 2>/dev/null || true
cp "$DIR/MacFaceID/pam/pam_face.c" "$MACFACEID_DEST/pam/" 2>/dev/null || true
cp "$DIR/MacFaceID/pam/install_pam.sh" "$MACFACEID_DEST/pam/" 2>/dev/null || true
cp "$DIR/MacFaceID/pam/pam_cvfp.c" "$MACFACEID_DEST/pam/" 2>/dev/null || true
cp "$DIR/MacFaceID/pam/install_cvfp_pam.sh" "$MACFACEID_DEST/pam/" 2>/dev/null || true
cp "$DIR/MacFaceID/pam/uninstall_cvfp_pam.sh" "$MACFACEID_DEST/pam/" 2>/dev/null || true
chmod +x "$MACFACEID_DEST/pam/"*.sh 2>/dev/null || true
if [ -x "$DIR/MacFaceID/ir_capture" ]; then
    cp "$DIR/MacFaceID/ir_capture" "$MACFACEID_DEST/"
    chmod +x "$MACFACEID_DEST/ir_capture"
fi
if [ -x "$DIR/MacFaceID/cvfp_tool" ]; then
    cp "$DIR/MacFaceID/cvfp_tool" "$MACFACEID_DEST/"
    chmod +x "$MACFACEID_DEST/cvfp_tool"
fi
if [ -x "$DIR/MacFaceID/fp_tool" ] && [ -f "$DIR/MacFaceID/libfprint-2.2.dylib" ]; then
    cp "$DIR/MacFaceID/libfprint-2.2.dylib" "$MACFACEID_DEST/"
    cp "$DIR/MacFaceID/fp_tool" "$MACFACEID_DEST/"
    chmod +x "$MACFACEID_DEST/libfprint-2.2.dylib" "$MACFACEID_DEST/fp_tool"
fi
cp "$DIR/MacFaceID/models/"*.onnx "$MACFACEID_DEST/models/" 2>/dev/null || true

if [ -d "$DIR/MacFaceID/python_x86" ]; then
    ditto "$DIR/MacFaceID/python_x86" "$MACFACEID_DEST/python_x86"
    ln -sfn "python_x86" "$MACFACEID_DEST/python"
    "$MACFACEID_DEST/python/bin/python3" -c "import cv2, numpy, encodings, json, ctypes, subprocess, getpass, pwd, signal, queue, threading" 2>/dev/null || true
fi

# Clean any stray .DS_Store or top-level MacFaceID script __pycache__ before signing
# (Preserve python_x86's own precompiled stdlib __pycache__ so Python never writes new .pyc files into the signed bundle.)
find "$APP_OUT" -name ".DS_Store" -delete
rm -rf "$MACFACEID_DEST/__pycache__" "$MACFACEID_DEST/pam/__pycache__" 2>/dev/null || true

# 4. Codesign cleanly
IDENTITY=""
if [ "$ADHOC_SIGN" != "1" ]; then
    IDENTITY=$(security find-identity -p codesigning -v | grep "Apple Development" | head -n1 | awk -F'"' '{print $2}')
fi
if [ -z "$IDENTITY" ]; then
    echo "[+] Signing with ad-hoc identity and camera entitlements..."
    if [ -x "$MACFACEID_DEST/ir_capture" ]; then
        codesign --force -s - "$MACFACEID_DEST/ir_capture"
    fi
    if [ -x "$MACFACEID_DEST/cvfp_tool" ]; then
        codesign --force -s - "$MACFACEID_DEST/cvfp_tool"
    fi
    if [ -f "$MACFACEID_DEST/libfprint-2.2.dylib" ]; then
        codesign --force -s - "$MACFACEID_DEST/libfprint-2.2.dylib"
    fi
    if [ -x "$MACFACEID_DEST/fp_tool" ]; then
        codesign --force -s - "$MACFACEID_DEST/fp_tool"
    fi
    codesign --force -s - --entitlements "$DIR/camera.entitlements" -r='designated => identifier "com.sukrutmannari.glance"' "$APP_OUT"
else
    echo "[+] Signing with identity: $IDENTITY..."
    if [ -x "$MACFACEID_DEST/ir_capture" ]; then
        codesign --force -s "$IDENTITY" "$MACFACEID_DEST/ir_capture"
    fi
    if [ -x "$MACFACEID_DEST/cvfp_tool" ]; then
        codesign --force -s "$IDENTITY" "$MACFACEID_DEST/cvfp_tool"
    fi
    if [ -f "$MACFACEID_DEST/libfprint-2.2.dylib" ]; then
        codesign --force -s "$IDENTITY" "$MACFACEID_DEST/libfprint-2.2.dylib"
    fi
    if [ -x "$MACFACEID_DEST/fp_tool" ]; then
        codesign --force -s "$IDENTITY" "$MACFACEID_DEST/fp_tool"
    fi
    codesign --force -s "$IDENTITY" --entitlements "$DIR/camera.entitlements" "$APP_OUT"
fi

codesign --verify --strict "$APP_OUT"
echo "=== Built and verified: $APP_OUT ==="
