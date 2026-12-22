# Glance V2 for Hackintosh — Windows Hello IR & ControlVault 3 Fingerprint Unlock

Lock-screen biometric unlock and hardened `sudo` PAM authentication for Intel (`x86_64`) Hackintoshes on macOS 15+, combining:
- **Windows Hello IR sensor** (plus automatic RGB webcam fallback) via static `ir_capture`, and
- **Broadcom ControlVault 3 / 3+ (`0a5c:5840`–`5845`) Touch ID** via static `cvfp_tool` (ECDH P-256 + AES-128-CBC + HMAC-SHA256 + host timestamp sync).

Based on **[Glance](https://github.com/jonnyoo/glance)** by Jonathan Zhou (MIT), with ControlVault 3 protocol research from **[controlvault3-fingerprint](https://github.com/Amossella/controlvault3-fingerprint)** (Amos Lobianco & ETH-4711).

---

## How Both Sensors Work in User Space (No Kexts Needed)

### 1. Windows Hello IR Camera (`ir_capture`)
Many Windows laptops (Dell Latitude/XPS, ThinkPad, HP EliteBook/Spectre, etc.) expose two UVC video streams (`IF#0 → IF#1` RGB and `IF#2 → IF#3` IR). macOS `UVCAssistant` leaves the secondary IR interface unclaimed, so Glance's static `ir_capture` (`libusb-1.0` + `IOKit`) locks onto IR-lit strobe frames directly in user space without breaking Photo Booth / FaceTime or requiring kexts.

### 2. Broadcom ControlVault 3 / 3+ Fingerprint (`cvfp_tool`)
Dell Latitude / Precision laptops with Broadcom BCM58200 / ControlVault 3 (`0a5c:5840`–`5845`) expose USB Interface 0 unclaimed on macOS. Glance's static `cvfp_tool` (`libusb-1.0` + OpenSSL `libcrypto`) runs an ephemeral ECDH P-256 + AES-128-CBC + HMAC-SHA256 secure channel directly in C, including interrupt-type-5 host-timestamp sync (`0x05 → 0x40/0x0d`) needed by Latitude 7400 / newer Citadel firmware.

**Security model for fingerprint verification:**
- Verification **always fails closed** against your explicit enrolled handle/template-ID allowlist (`0x2F` / `0x73`) — **no wildcard matching**.
- Non-Broadcom readers (Synaptics, Goodix, ELAN, Validity, Egis) and older ControlVault 1/2 readers are accurately reported by `cvfp_tool scan` as unsupported and fail closed.
- User fingerprint profiles live in `~/Library/Application Support/Glance/fingerprints/<user>.json` (`0700` dir, `0600` file).
- Terminal `sudo` PAM (`pam_cvfp.so`) NEVER executes Python or writable user scripts as root — it validates and runs only immutable root-owned `/usr/local/libexec/glance/cvfp_tool` against root-owned `0600` templates in `/Library/Application Support/Glance/pam_fp/<user>.json`.

---

## Built-In On-Device USB Sensor Checkers

1. **Inside Glance UI (Recommended)**:
   - **Windows Hello IR**: Open **Glance → Settings → Camera → USB IR Sensor Checker → Scan USB**
   - **ControlVault 3 Fingerprint**: Open **Glance → Settings → Fingerprint → On-Device USB Fingerprint Checker → Scan USB**
2. **Terminal / Quick Check Script**:
   Double-click **`Check-USB-IR-Sensor.command`** (scans BOTH USB IR cameras and USB fingerprint sensors) or run:
   ```bash
   /Applications/Glance.app/Contents/Resources/MacFaceID/ir_capture --scan
   /Applications/Glance.app/Contents/Resources/MacFaceID/cvfp_tool scan
   ```

---

## Installation (Prebuilt Hackintosh Release)

1. Move **`Glance.app`** to `/Applications`.
2. If macOS Gatekeeper blocks the ad-hoc signed download from opening, clear the quarantine attribute first:
   ```bash
   xattr -cr /Applications/Glance.app
   ```
3. Ensure your Hackintosh OpenCore USB port map (`UTBMap.kext` / `USBMap.kext`) exposes the internal `HSxx` ports for your camera and ControlVault 3 reader.
4. Launch **Glance** from `/Applications`, grant **Camera** and **Accessibility** when prompted, and complete onboarding.
5. Enroll your face in **Settings → Face** and/or your fingers in **Settings → Fingerprint → Add Fingerprint**.

### Optional: Hardened `sudo` Biometric PAM (Face ID & Fingerprint)

Double-click **`Install-PAM-Sudo.command`** or run directly:
```bash
# Windows Hello IR / Face ID sudo PAM
sudo bash /Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_pam.sh

# Hardened ControlVault 3 Fingerprint sudo PAM (root-owned verifier + template sync)
sudo bash /Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_cvfp_pam.sh
```
When adding or deleting fingerprints later, re-sync the root-owned PAM allowlist:
```bash
sudo bash /Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_cvfp_pam.sh --sync-only
```

---

## Building From Source (Xcode Command Line Tools)

Requires Apple Command Line Tools (`swiftc`, `clang`), Homebrew `libusb` (`brew install libusb`), and Homebrew `openssl@3` (`brew install openssl@3`):

```bash
# Ad-hoc signed build (ready for local use or sharing)
bash build_glance_direct.sh --recompile --adhoc

# Package redistributable Hackintosh DMG + ZIP + checksums (strips personal data/templates)
bash build_hackintosh_release.sh --adhoc
```

*(Omit `--adhoc` if you want to sign locally with your own `Apple Development` certificate.)*

---

## Tradeoffs & Notes

- **Security model**: Lock-screen unlock types your Keychain-encrypted macOS password strictly to `com.apple.loginwindow`'s PID via Accessibility, re-checking `CGSessionScreenIsLocked` before every keystroke. FileVault pre-boot login still requires your password.
- **USB sleep/wedge safety**: Glance arms ControlVault 3 only for bounded lock/wake windows and cleanly cancels (`SIGTERM → 0x68/0x04`) when sleeping or unlocking, avoiding USB endpoint wedging. If a BCM58200 chip ever stops enumerating after deep sleep, perform a full **Shutdown** (not Reboot) for 10 seconds before powering back on.
- **Privacy**: All face embeddings, fingerprint handles, and Keychain credentials stay 100% offline on your Mac.

## Credits

- **[Glance](https://github.com/jonnyoo/glance)** by Jonathan Zhou (MIT License)
- **[controlvault3-fingerprint](https://github.com/Amossella/controlvault3-fingerprint)** by Amos Lobianco & ETH-4711 (MIT License) + **[controlvault-fingerprint-passkey-toolkit](https://github.com/GrecAndrei/controlvault-fingerprint-passkey-toolkit)** host timestamp sync
- **[OpenCV Zoo YuNet & SFace](https://github.com/opencv/opencv_zoo)** / **[InsightFace](https://github.com/deepinsight/insightface)**
- **[The Boring Notch](https://github.com/TheBoredTeam/boring.notch)** & **[Alcove](https://tryalcove.com)**
- **[libusb](https://libusb.info/)** & **[OpenSSL](https://www.openssl.org/)**
