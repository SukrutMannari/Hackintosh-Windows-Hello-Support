#!/usr/bin/env bash
set -e

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_MACFACEID="/Applications/Glance.app/Contents/Resources/MacFaceID"
if [ ! -d "$APP_MACFACEID" ]; then
    APP_MACFACEID="$(cd "$DIR/.." && pwd)"
fi

CONSOLE_USER="${SUDO_USER:-$(stat -f '%Su' /dev/console 2>/dev/null || echo "$USER")}"
USER_HOME="$(eval echo "~$CONSOLE_USER")"
USER_MACFACEID="$USER_HOME/.macfaceid"

echo "=== Installing Glance PAM sudo Face ID (for user: $CONSOLE_USER) ==="

if [ "$EUID" -ne 0 ]; then
    echo "Please run with sudo: sudo bash \"$0\""
    exit 1
fi

mkdir -p "$USER_MACFACEID/models" "$USER_MACFACEID/templates" /usr/local/lib/pam

# Sync helper scripts, IR tool, models, and python symlink without overwriting existing enrolled templates
for f in ir_capture ir_camera.py verify_face.py enroll_face.py face_profiles.py; do
    if [ -e "$APP_MACFACEID/$f" ]; then
        cp "$APP_MACFACEID/$f" "$USER_MACFACEID/$f"
    fi
done
[ -x "$USER_MACFACEID/ir_capture" ] && chmod +x "$USER_MACFACEID/ir_capture"
cp -n "$APP_MACFACEID/models/"*.onnx "$USER_MACFACEID/models/" 2>/dev/null || true

if [ -x "$APP_MACFACEID/python/bin/python3" ]; then
    ln -sfn "$APP_MACFACEID/python" "$USER_MACFACEID/python"
    ln -sfn "$APP_MACFACEID/python" "$USER_MACFACEID/venv"
fi

if [ ! -f "$USER_MACFACEID/config.json" ]; then
    printf '{\n  "camera_source" : "auto"\n}\n' > "$USER_MACFACEID/config.json"
fi

chown -R "$CONSOLE_USER:staff" "$USER_MACFACEID"

# Build & install pam_face.so (universal if clang supports arm64+x86_64, fallback to host arch)
PAM_OUT="/usr/local/lib/pam/pam_face.so"
if clang -shared -undefined dynamic_lookup -arch x86_64 -arch arm64 -O2 "$DIR/pam_face.c" -o "$PAM_OUT" 2>/dev/null; then
    echo "[+] Built universal pam_face.so -> $PAM_OUT"
else
    clang -shared -undefined dynamic_lookup -O2 "$DIR/pam_face.c" -o "$PAM_OUT"
    echo "[+] Built pam_face.so ($(uname -m)) -> $PAM_OUT"
fi
chmod 755 "$PAM_OUT"

# Configure /etc/pam.d/sudo_local non-destructively (persists across macOS updates)
SUDO_LOCAL="/etc/pam.d/sudo_local"
if [ -f "$SUDO_LOCAL" ]; then
    cp "$SUDO_LOCAL" "${SUDO_LOCAL}.bak.$(date +%Y%m%d%H%M%S)"
fi

if [ ! -f "$SUDO_LOCAL" ] || ! grep -q "pam_face.so" "$SUDO_LOCAL"; then
    TMP_PAM="$(mktemp)"
    printf "# Glance Windows Hello IR / Face ID for sudo\nauth       sufficient     /usr/local/lib/pam/pam_face.so\n" > "$TMP_PAM"
    if [ -f "$SUDO_LOCAL" ]; then
        cat "$SUDO_LOCAL" >> "$TMP_PAM"
    fi
    mv "$TMP_PAM" "$SUDO_LOCAL"
    chmod 444 "$SUDO_LOCAL"
    echo "[+] Enabled pam_face.so in $SUDO_LOCAL"
else
    echo "[+] pam_face.so already configured in $SUDO_LOCAL"
fi

echo ""
echo "Done! Enroll your face in Glance Settings -> Your Face first, then test 'sudo -v' in a new terminal."
