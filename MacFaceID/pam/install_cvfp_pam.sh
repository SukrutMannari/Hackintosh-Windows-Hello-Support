#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_MACFACEID="/Applications/Glance.app/Contents/Resources/MacFaceID"
if [ ! -d "$APP_MACFACEID" ] || [ ! -x "$APP_MACFACEID/cvfp_tool" ]; then
    APP_MACFACEID="$(cd "$DIR/.." && pwd)"
fi

if [ "$EUID" -ne 0 ]; then
    echo "Please run with sudo: sudo bash \"$0\" [options]"
    exit 1
fi

SYNC_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --sync-only) SYNC_ONLY=1 ;;
    esac
done

CONSOLE_USER="${SUDO_USER:-$(stat -f '%Su' /dev/console 2>/dev/null || echo "$USER")}"
if [ -z "$CONSOLE_USER" ] || [ "$CONSOLE_USER" = "root" ]; then
    echo "ERROR: Could not determine non-root console user."
    exit 1
fi
USER_HOME="$(dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)"
if [ -z "$USER_HOME" ]; then
    USER_HOME="$(eval echo "~$CONSOLE_USER")"
fi

HELPER_SRC="$APP_MACFACEID/cvfp_tool"
if [ ! -x "$HELPER_SRC" ]; then
    echo "ERROR: Missing compiled cvfp_tool binary at $HELPER_SRC"
    exit 1
fi

echo "=== Installing Hardened Glance Touch ID PAM sudo (user: $CONSOLE_USER) ==="

# 1. Install immutable root-owned helpers (cvfp_tool + fp_tool + libfprint-2.2.dylib)
install -d -o root -g wheel -m 0755 /usr/local/libexec /usr/local/libexec/glance
install -o root -g wheel -m 0755 "$HELPER_SRC" /usr/local/libexec/glance/cvfp_tool
echo "[+] Installed root-owned verifier -> /usr/local/libexec/glance/cvfp_tool"

if [ -x "$APP_MACFACEID/fp_tool" ] && [ -f "$APP_MACFACEID/libfprint-2.2.dylib" ]; then
    install -o root -g wheel -m 0755 "$APP_MACFACEID/libfprint-2.2.dylib" /usr/local/libexec/glance/libfprint-2.2.dylib
    install -o root -g wheel -m 0755 "$APP_MACFACEID/fp_tool" /usr/local/libexec/glance/fp_tool
    echo "[+] Installed root-owned multi-vendor verifier -> /usr/local/libexec/glance/fp_tool + libfprint-2.2.dylib"
fi

# 2. Sync root-owned PAM template stores (ControlVault 3 + libfprint)
PAM_STORE_DIR="/Library/Application Support/Glance/pam_fp"
FP_PAM_STORE_DIR="/Library/Application Support/Glance/pam_fp/fprint"
install -d -o root -g wheel -m 0755 "/Library/Application Support/Glance"
install -d -o root -g wheel -m 0700 "$PAM_STORE_DIR"
install -d -o root -g wheel -m 0700 "$FP_PAM_STORE_DIR"

GLANCE_STORE="$USER_HOME/Library/Application Support/Glance/fingerprints/${CONSOLE_USER}.json"
LEGACY_CVFP_JSON="$USER_HOME/Library/Application Support/ControlVaultFP/mac_template.json"
LEGACY_TID_RAW="$USER_HOME/.cvfp_template_id"
ROOT_STORE="$PAM_STORE_DIR/${CONSOLE_USER}.json"

GLANCE_FP_STORE="$USER_HOME/Library/Application Support/Glance/fingerprints/fprint/${CONSOLE_USER}.json"
ROOT_FP_STORE="$FP_PAM_STORE_DIR/${CONSOLE_USER}.json"

/usr/bin/python3 - "$CONSOLE_USER" "$GLANCE_STORE" "$LEGACY_CVFP_JSON" "$LEGACY_TID_RAW" "$ROOT_STORE" "$GLANCE_FP_STORE" "$ROOT_FP_STORE" <<'PYEOF'
import json, os, sys

user, glance_path, legacy_json, legacy_raw, out_cv_path, glance_fp_path, out_fp_path = sys.argv[1:8]

def write_root_json(out_path, payload):
    tmp = out_path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(payload, f, indent=2)
    os.chmod(tmp, 0o600)
    os.chown(tmp, 0, 0)
    os.replace(tmp, out_path)

# A. ControlVault 3/3+
cv_profiles = []
if os.path.isfile(glance_path) and not os.path.islink(glance_path):
    with open(glance_path, "r", encoding="utf-8") as f:
        data = json.load(f)
    for item in data.get("profiles", []):
        if item.get("enabled", True) and (item.get("handle") or item.get("templateId")):
            cv_profiles.append({
                "id": str(item.get("id", "")),
                "name": str(item.get("name", "Fingerprint")),
                "handle": int(item.get("handle") or 0),
                "templateId": str(item.get("templateId") or ""),
                "enabled": True,
            })
elif os.path.isfile(legacy_json) and not os.path.islink(legacy_json):
    with open(legacy_json, "r", encoding="utf-8") as f:
        data = json.load(f)
    for idx, item in enumerate(data.get("templates", [])):
        if item.get("handle") or item.get("id"):
            cv_profiles.append({
                "id": f"migrated_{idx + 1}",
                "name": str(item.get("name") or f"Finger {idx + 1}"),
                "handle": int(item.get("handle") or 0),
                "templateId": str(item.get("id") or ""),
                "enabled": True,
            })
elif os.path.isfile(legacy_raw) and not os.path.islink(legacy_raw):
    with open(legacy_raw, "rb") as f:
        raw = f.read(20)
    if len(raw) == 20:
        cv_profiles.append({
            "id": "migrated_raw",
            "name": "Migrated Fingerprint",
            "handle": 0,
            "templateId": raw.hex(),
            "enabled": True,
        })

write_root_json(out_cv_path, {"version": 1, "profiles": cv_profiles})
print(f"[+] Synced {len(cv_profiles)} ControlVault 3 profile(s) -> {out_cv_path} (root:wheel 0600)")

# B. Multi-vendor libfprint
fp_profiles = []
if os.path.isfile(glance_fp_path) and not os.path.islink(glance_fp_path):
    with open(glance_fp_path, "r", encoding="utf-8") as f:
        data = json.load(f)
    for item in data.get("profiles", []):
        if (
            item.get("enabled") is True
            and item.get("username") == user
            and item.get("driver")
            and item.get("deviceId")
            and item.get("printB64")
        ):
            fp_profiles.append({
                "id": str(item.get("id", "")),
                "name": str(item.get("name", "Fingerprint")),
                "finger": str(item.get("finger", "right-index-finger")),
                "driver": str(item.get("driver")),
                "deviceId": str(item.get("deviceId")),
                "username": user,
                "enabled": True,
                "createdAt": int(item.get("createdAt") or 0),
                "printB64": str(item.get("printB64")),
            })

write_root_json(out_fp_path, {"version": 1, "backend": "libfprint", "profiles": fp_profiles})
print(f"[+] Synced {len(fp_profiles)} libfprint profile(s) -> {out_fp_path} (root:wheel 0600)")
PYEOF

if [ "$SYNC_ONLY" = "1" ]; then
    echo "Done (--sync-only)."
    exit 0
fi

# 3. Compile & install hardened pam_cvfp.so
install -d -o root -g wheel -m 0755 /usr/local/lib/pam
PAM_OUT="/usr/local/lib/pam/pam_cvfp.so"
if clang -shared -undefined dynamic_lookup -arch x86_64 -arch arm64 -O2 "$DIR/pam_cvfp.c" -o "$PAM_OUT" 2>/dev/null; then
    echo "[+] Built universal pam_cvfp.so -> $PAM_OUT"
else
    clang -shared -undefined dynamic_lookup -O2 "$DIR/pam_cvfp.c" -o "$PAM_OUT"
    echo "[+] Built pam_cvfp.so ($(uname -m)) -> $PAM_OUT"
fi
chown root:wheel "$PAM_OUT"
chmod 755 "$PAM_OUT"

# 4. Update /etc/pam.d/sudo_local safely (backing up previous file)
SUDO_LOCAL="/etc/pam.d/sudo_local"
if [ -f "$SUDO_LOCAL" ]; then
    cp "$SUDO_LOCAL" "${SUDO_LOCAL}.bak.$(date +%Y%m%d%H%M%S)"
fi

TMP_PAM="$(mktemp)"
if [ -f "$SUDO_LOCAL" ]; then
    grep -v "pam_cvfp\.so" "$SUDO_LOCAL" > "$TMP_PAM" || true
fi
printf "auth       sufficient     /usr/local/lib/pam/pam_cvfp.so 10\n" >> "$TMP_PAM"
chown root:wheel "$TMP_PAM"
chmod 444 "$TMP_PAM"
mv "$TMP_PAM" "$SUDO_LOCAL"

echo "[+] Enabled hardened pam_cvfp.so in $SUDO_LOCAL:"
cat "$SUDO_LOCAL"
echo ""
echo "Security note: sudo PAM uses only root-owned binaries and templates."
echo "Re-run 'sudo bash \"$0\" --sync-only' whenever you add, disable, or delete fingers."
