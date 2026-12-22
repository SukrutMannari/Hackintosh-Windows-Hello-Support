# Glance V2 for Hackintosh — Windows Hello IR & Universal Touch ID Unlock

Lock-screen biometric unlock and hardened `sudo` PAM authentication for Intel (`x86_64`) Hackintoshes on macOS 15+, combining:
- **Windows Hello IR sensor** (plus automatic RGB webcam fallback) via static `ir_capture`,
- **Broadcom ControlVault 3 / 3+** (`0a5c:5840`–`5845`, `5864`–`5867`) Touch ID via static `cvfp_tool` (ECDH P-256 + AES-128-CBC + HMAC-SHA256 + host timestamp sync), and
- **Multi-vendor USB fingerprint sensors** (~266 models across Synaptics, Goodix MOC, ELAN, EgisTec, FPC, FocalTech, Realtek, Microarray, UPEK, AuthenTec, Validity, DigitalPersona, NextBiometrics, SecuGen, Veridicom) via `fp_tool` + dynamically bundled `libfprint-2.2.dylib` (LGPL-2.1+).

Based on **[Glance](https://github.com/jonnyoo/glance)** by Jonathan Zhou (MIT), **[controlvault3-fingerprint](https://github.com/Amossella/controlvault3-fingerprint)** (Amos Lobianco & ETH-4711), and **[libfprint](https://gitlab.freedesktop.org/libfprint/libfprint)** (Bastien Nocera, Daniel Drake, Benjamin Berg & contributors).

---

## How Both Biometrics Work in User Space (No Kexts Needed)

### 1. Windows Hello IR Camera (`ir_capture`)
Many Windows laptops (Dell Latitude/XPS, ThinkPad, HP EliteBook/Spectre, etc.) expose two UVC video streams (`IF#0 → IF#1` RGB and `IF#2 → IF#3` IR). macOS `UVCAssistant` leaves the secondary IR interface unclaimed, so Glance's static `ir_capture` (`libusb-1.0` + `IOKit`) locks onto IR-lit strobe frames directly in user space without breaking Photo Booth / FaceTime or requiring kexts.

### 2. Broadcom ControlVault 3 / 3+ (`cvfp_tool`) & Multi-Vendor USB (`fp_tool` + `libfprint`)
- **ControlVault 3 / 3+ (`0a5c:5840`–`5845`, `5864`–`5867`)**: `cvfp_tool` (`libusb-1.0` + static OpenSSL `libcrypto`) negotiates an ephemeral ECDH P-256 + AES-128-CBC + HMAC-SHA256 session in C, including interrupt-type-5 host-timestamp sync (`0x05 → 0x40/0x0d`).
- **266 `libfprint` USB Models (32 upstream drivers)**: `fp_tool` uses a macOS-compiled `libfprint-2.2.dylib` (`libgusb`, `glib`, `pixman`, `openssl`, `libusb` baked inside the single dylib — zero Homebrew runtime dependencies) for Match-on-Chip hardware matching (`Synaptics`, `Goodix MOC`, `ELAN MOC`, `EgisTec MOC`, `FPC MOC`, `FocalTech MOC`, `Realtek MOC`, `MAFP MOC`) and NIST NBIS minutiae matching (`ELAN`, `Validity`, `AuthenTec`, `UPEK`, `DigitalPersona`, `NextBiometrics`, `SecuGen`, `Veridicom`).

**Fail-Closed Security Model:**
- **No wildcard matching**: `cvfp_tool` checks enrolled handles/template IDs (`0x2F` / `0x73`); `fp_tool` binds deserialized `FpPrint` records strictly to `(username, driver, deviceId, enabled == true)`. Removing or pausing a finger blocks it immediately.
- **No insecure fallback**: Sensors that require closed proprietary Windows blobs or Linux-only interfaces — including Broadcom ControlVault 2 (`0a5c:5830`–`5835`), closed Goodix TLS models (`27c6:55b4`/`538d`), closed Validity `138a:0090`/`0097`, and internal SPI/I2C-only sensors — remain explicitly unsupported and fail closed.
- **0600 stores & immutable root-owned PAM (`pam_cvfp.so`)**: User stores live at `0600` inside `0700` dirs (`O_NOFOLLOW`, regular-file verified). Terminal `sudo` PAM validates and invokes only root-owned binaries (`cvfp_tool` / `fp_tool` + `libfprint-2.2.dylib` in `/usr/local/libexec/glance/`) against root-owned `0600` allowlists in `/Library/Application Support/Glance/pam_fp/` with a scrubbed `execle` environment (`PATH=/usr/bin:/bin`, `HOME=/var/empty`).

---

## Built-In On-Device USB Sensor Checkers

1. **Inside Glance UI (Recommended)**:
   - **Windows Hello IR**: Open **Glance → Settings → Camera → USB IR Sensor Checker → Scan USB**
   - **Fingerprint**: Open **Glance → Settings → Fingerprint → On-Device USB Fingerprint Checker → Scan USB**
2. **Terminal / Quick Check Script**:
   Double-click **`Check-USB-IR-Sensor.command`** (scans IR cameras, ControlVault 3/3+, and `libfprint` sensors) or run:
   ```bash
   /Applications/Glance.app/Contents/Resources/MacFaceID/ir_capture --scan
   /Applications/Glance.app/Contents/Resources/MacFaceID/cvfp_tool scan
   /Applications/Glance.app/Contents/Resources/MacFaceID/fp_tool scan
   ```

---

## Installation (Prebuilt Hackintosh Release)

1. Move **`Glance.app`** to `/Applications`.
2. If macOS Gatekeeper blocks the ad-hoc signed download from opening, clear the quarantine attribute first:
   ```bash
   xattr -cr /Applications/Glance.app
   ```
3. Ensure your Hackintosh OpenCore USB port map (`UTBMap.kext` / `USBMap.kext`) exposes the internal `HSxx` ports for your camera and USB fingerprint reader.
4. Launch **Glance** from `/Applications`, grant **Camera** and **Accessibility** when prompted, and complete onboarding.
5. Enroll your face in **Settings → Face** and/or your fingers in **Settings → Fingerprint → Add Fingerprint**.

### Optional: Hardened `sudo` Biometric PAM (Face ID & Fingerprint)

Double-click **`Install-PAM-Sudo.command`** or run directly:
```bash
# Windows Hello IR / Face ID sudo PAM
sudo bash /Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_pam.sh

# Hardened Touch ID Fingerprint sudo PAM (ControlVault 3 + libfprint, root-owned helpers & stores)
sudo bash /Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_cvfp_pam.sh
```
When adding, pausing, or deleting fingerprints later, re-sync the root-owned PAM allowlists:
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

---

## Tradeoffs & Notes

- **Security model**: Lock-screen unlock types your Keychain-encrypted macOS password strictly to `com.apple.loginwindow`'s PID via Accessibility, re-checking `CGSessionScreenIsLocked` before every keystroke. FileVault pre-boot login still requires your password.
- **USB sleep/wedge safety**: Glance arms ControlVault 3/3+ and `libfprint` sensors only for bounded lock/wake windows and cleanly cancels (`SIGTERM → 0x68/0x04` / `g_cancellable_cancel`) when sleeping or unlocking. If a BCM58200 chip ever stops enumerating after deep sleep, perform a full **Shutdown** (not Reboot) for 10 seconds before powering back on.
- **Privacy**: All face embeddings, fingerprint templates, and Keychain credentials stay 100% offline on your Mac.

## Credits & Licenses

- **[Glance](https://github.com/jonnyoo/glance)** by Jonathan Zhou (MIT License)
- **[libfprint](https://gitlab.freedesktop.org/libfprint/libfprint)** by Bastien Nocera, Daniel Drake, Benjamin Berg & contributors (LGPL-2.1+, dynamically linked by `fp_tool` via `libfprint-2.2.dylib`; see `LGPL-2.1-NOTICE.txt`)
- **[controlvault3-fingerprint](https://github.com/Amossella/controlvault3-fingerprint)** by Amos Lobianco & ETH-4711 (MIT License) + **[controlvault-fingerprint-passkey-toolkit](https://github.com/GrecAndrei/controlvault-fingerprint-passkey-toolkit)** host timestamp sync
- **[OpenCV Zoo YuNet & SFace](https://github.com/opencv/opencv_zoo)** / **[InsightFace](https://github.com/deepinsight/insightface)**
- **[The Boring Notch](https://github.com/TheBoredTeam/boring.notch)** & **[Alcove](https://tryalcove.com)**
- **[libusb](https://libusb.info/)** & **[OpenSSL](https://www.openssl.org/)**
