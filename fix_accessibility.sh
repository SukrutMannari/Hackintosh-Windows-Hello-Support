#!/bin/bash
set -e

echo "=== Fixing Glance Accessibility & Code Signature ==="

# 1. Kill any running instance of Glance
echo "[+] Stopping running Glance instances..."
killall glance 2>/dev/null || true

# 2. Fix app bundle permissions so current user owns them
echo "[+] Restoring ownership of /Applications/Glance.app to $(whoami)..."
sudo chown -R "$(whoami):staff" /Applications/Glance.app /Applications/FaceScanner.app 2>/dev/null || true

# 3. Detect Apple Development identity or fallback to ad-hoc
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENTITLEMENTS="$DIR/camera.entitlements"

IDENTITY=$(security find-identity -p codesigning -v | grep "Apple Development" | head -n1 | awk -F'"' '{print $2}')
if [ -z "$IDENTITY" ]; then
    IDENTITY="-"
    echo "[+] Using ad-hoc identity"
else
    echo "[+] Using Apple Development identity: $IDENTITY"
fi

sign_app() {
    local app="$1"
    if [ -d "$app/Contents/Frameworks/Sparkle.framework" ]; then
        codesign --force -s "$IDENTITY" "$app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc" 2>/dev/null || true
        codesign --force -s "$IDENTITY" "$app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc" 2>/dev/null || true
        codesign --force -s "$IDENTITY" "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" 2>/dev/null || true
        codesign --force -s "$IDENTITY" "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app" 2>/dev/null || true
        codesign --force -s "$IDENTITY" "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle" 2>/dev/null || true
        codesign --force -s "$IDENTITY" "$app/Contents/Frameworks/Sparkle.framework" 2>/dev/null || true
    fi
    codesign --force -s "$IDENTITY" --entitlements "$ENTITLEMENTS" "$app"
}

echo "[+] Codesigning Glance.app..."
sign_app "/Applications/Glance.app"

if [ -d "/Applications/FaceScanner.app" ]; then
    echo "[+] Codesigning FaceScanner.app..."
    sign_app "/Applications/FaceScanner.app"
fi

# 4. Clear stale/conflicting TCC records for both Accessibility and Camera
echo "[+] Resetting stale Accessibility and Camera approval records..."
tccutil reset Accessibility com.sukrutmannari.glance 2>/dev/null || true
tccutil reset Accessibility com.jonathan.glance 2>/dev/null || true
tccutil reset Camera com.sukrutmannari.glance 2>/dev/null || true
tccutil reset Camera com.jonathan.glance 2>/dev/null || true

echo ""
echo "=== Done! ==="
echo "Now launch Glance: open /Applications/Glance.app"
echo "Then toggle Glance to ON in System Settings -> Accessibility."
echo "It will now save permanently and never ask again!"
