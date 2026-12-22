#!/usr/bin/env bash
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
    echo "Please run with sudo: sudo bash \"$0\""
    exit 1
fi

SUDO_LOCAL="/etc/pam.d/sudo_local"
if [ -f "$SUDO_LOCAL" ]; then
    cp "$SUDO_LOCAL" "${SUDO_LOCAL}.bak.$(date +%Y%m%d%H%M%S)"
    TMP_PAM="$(mktemp)"
    grep -v "pam_cvfp\.so" "$SUDO_LOCAL" > "$TMP_PAM" || true
    chown root:wheel "$TMP_PAM"
    chmod 444 "$TMP_PAM"
    mv "$TMP_PAM" "$SUDO_LOCAL"
    echo "[+] Removed pam_cvfp.so from $SUDO_LOCAL"
fi

rm -f /usr/local/lib/pam/pam_cvfp.so
rm -f /usr/local/libexec/glance/cvfp_tool
rm -f /usr/local/libexec/glance/fp_tool
rm -f /usr/local/libexec/glance/libfprint-2.2.dylib
rm -rf /Library/Application\ Support/Glance/pam_fp
rm -f /var/run/glance-cvfp.lock
rm -f /var/run/glance-fp.lock
echo "[+] Removed hardened Glance Touch ID PAM files."
