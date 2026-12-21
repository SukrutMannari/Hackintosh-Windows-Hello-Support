#!/usr/bin/env bash
set -e

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAM_SCRIPT=""

for cand in \
    "/Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_pam.sh" \
    "$HERE/Glance.app/Contents/Resources/MacFaceID/pam/install_pam.sh" \
    "$HERE/MacFaceID/pam/install_pam.sh"; do
    if [ -f "$cand" ]; then
        PAM_SCRIPT="$cand"
        break
    fi
done

if [ -z "$PAM_SCRIPT" ]; then
    echo "ERROR: Could not locate MacFaceID PAM installer script."
    [ -t 0 ] && read -r -p "Press Return to close..." _
    exit 1
fi

echo "Installing Glance PAM sudo module (sudo password required once)..."
sudo bash "$PAM_SCRIPT"
[ -t 0 ] && read -r -p "Press Return to close..." _ || true
