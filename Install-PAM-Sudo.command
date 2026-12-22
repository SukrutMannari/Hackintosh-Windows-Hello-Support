#!/usr/bin/env bash
set -e

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_MACFACEID="/Applications/Glance.app/Contents/Resources/MacFaceID"
if [ ! -d "$APP_MACFACEID" ]; then
    APP_MACFACEID="$HERE/Glance.app/Contents/Resources/MacFaceID"
fi
if [ ! -d "$APP_MACFACEID" ] && [ -d "$HERE/MacFaceID/pam" ]; then
    APP_MACFACEID="$HERE/MacFaceID"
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
echo "  2) Multi-Vendor Fingerprint (ControlVault 3/3+ & libfprint — hardened pam_cvfp.so)"
echo "  3) Both Face ID and Multi-Vendor Fingerprint"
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
