<h1 align="center">
  <br>
  Hackintosh Windows Hello IR &amp; Multi-Vendor Touch ID Biometrics
  <br>
</h1>

<h3 align="center">Windows Hello IR face unlock, Multi-Vendor USB Touch ID (ControlVault 3/3+ &amp; 266 libfprint sensors), and hardened <code>sudo</code> PAM for Intel Hackintoshes — powered by Glance V2 + built-in USB hardware checkers</h3>

<p align="center">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-blue.svg"></a>
  <img alt="Platform: macOS 15+" src="https://img.shields.io/badge/macOS-15%2B%20(x86__64)-lightgrey.svg">
  <img alt="No Kexts Required" src="https://img.shields.io/badge/Drivers-User--Space%20USB%20(No%20Kexts)-brightgreen.svg">
</p>

---

**Hackintosh-Windows-Hello-Support** brings **Windows Hello infrared (IR) facial recognition** and **Multi-Vendor USB Touch ID (276 supported USB models across Broadcom ControlVault 3/3+ and 31 upstream `libfprint` drivers)** to Intel Hackintosh laptops and desktops on **macOS 15 Sequoia and newer** — **with zero kernel extensions, zero EFI edits, and strict fail-closed security.**

It packages **Glance V2** (based on Jonathan Zhou's MIT-licensed [Glance](https://github.com/jonnyoo/glance)) together with:
- **`ir_capture`** — static user-space USB UVC Windows Hello IR capture engine + on-device USB IR sensor checker
- **`cvfp_tool`** — static user-space Broadcom ControlVault 3/3+ (`0a5c:5840`–`5845`, `5864`–`5867`) ECDH P-256 + AES-128-CBC + HMAC-SHA256 fingerprint engine + multi-vendor USB fingerprint checker
- **`fp_tool` + `libfprint-2.2.dylib`** — hardened user-space `libfprint` engine (`LGPL-2.1+`) supporting 266 USB fingerprint sensors across Synaptics, Goodix MOC, ELAN, EgisTec, FPC, FocalTech, Realtek, UPEK, DigitalPersona, AuthenTec, Validity, NextBiometrics, SecuGen, and Veridicom
- **`pam_face.so` & hardened `pam_cvfp.so`** — optional `sudo` PAM biometric authentication via `/etc/pam.d/sudo_local`

---

## How Both Biometrics Work in User Space (No Kexts / No EFI Changes)

### 1. Windows Hello IR Camera (`ir_capture`)
Most Windows laptop webcams expose two UVC streams: RGB (`IF#0 → IF#1`, claimed by macOS `UVCAssistant` for FaceTime/Photo Booth) and monochrome IR (`IF#2 → IF#3`, left unclaimed). Glance's static `ir_capture` (`libusb-1.0` + `IOKit`) locks onto IR-lit strobe frames directly in user space, automatically falling back to RGB in clamshell mode or on non-IR webcams.

### 2. Multi-Vendor USB Touch ID (`cvfp_tool` & `fp_tool`)
- **Broadcom ControlVault 3 / 3+** (`VID 0x0A5C`, `PID 0x5840`–`0x5845`, `0x5864`–`0x5867` on Dell Latitude / Precision): Static `cvfp_tool` (`libusb-1.0` + static OpenSSL `libcrypto`) runs an ephemeral ECDH P-256 key agreement + AES-128-CBC + HMAC-SHA256 channel over unclaimed USB Interface 0, including interrupt-type-5 host-timestamp synchronization (`0x05 → 0x40/0x0d`).
- **266 USB Fingerprint Sensors (`fp_tool` + `libfprint-2.2.dylib`)**: Self-contained relocatable macOS build of upstream `libfprint` (`LGPL-2.1+`, zero external runtime dylib dependencies) supporting Match-on-Chip and host-matched USB readers from Synaptics, Goodix MOC, ELAN, EgisTec, FPC, FocalTech, Realtek, UPEK, DigitalPersona, AuthenTec, Validity, NextBiometrics, SecuGen, and Veridicom.

### Architecture

```mermaid
flowchart LR
    CAM["USB Combo Webcam\n(UVC 1.0 / 1.1 / 1.5)"] -->|"IF#2/IF#3 (IR) or UVC Fallback"| WORKER["YuNet + SFace Worker"]
    CV3["Broadcom CV3/3+ & 266 libfprint USB Readers"] -->|"ECDH+AES-GCM/HMAC or libfprint-2.2.dylib"| CVFP["cvfp_tool / fp_tool"]
    WORKER -->|"Match -> loginwindow PID ONLY"| GLANCE["Glance.app\n(Keychain AES-GCM + CGSession Lock Check)"]
    CVFP -->|"Allowlisted Handle Match (0x2F/0x73)"| GLANCE
    WORKER -->|"sudo Face ID"| PAMF["pam_face.so"]
    CVFP -->|"sudo Touch ID (Root-Owned Store 0600)"| PAMC["pam_cvfp.so"]
```

---

## Hardened Security Architecture

- **No wildcard fingerprint fallback**: `cvfp_tool verify` enforces an explicit enrolled `handle` (`0x2F`) or 20-byte `templateId` (`0x73`) and checks returned handles against your `0600` store; `fp_tool verify` enforces `0700`/`0600` regular-file (`O_NOFOLLOW`) template stores with strict binding of `driver`, `device_id`, `username`, and `enabled == true`. Removing or pausing a finger blocks it immediately.
- **Honest fail-closed hardware limits**: Unsupported sensors that rely on closed proprietary Windows blobs or kernel buses — ControlVault 1/2 (`0a5c:580x`/`583x`), closed Goodix TLS (`27C6:55B4`/`538D`), Validity `138A:0090`/`0097`, and Linux-only SPI/I2C `elanspi` devices — are classified as unsupported and fail closed rather than spoofing authentication.
- **Hardened `sudo` PAM (`pam_cvfp.so`)**: Never executes Python, writable scripts, or user-owned sockets as `root`. Validates root-owned (`0755`, non-symlink) `/usr/local/libexec/glance/cvfp_tool` or `/usr/local/libexec/glance/fp_tool` (plus root-owned `libfprint-2.2.dylib`) and root-owned (`0600` inside `0700`) stores under `/Library/Application Support/Glance/pam_fp/`, scrubbing the child environment (`PATH=/usr/bin:/bin`, `HOME=/var/empty`).
- **Safe lock-screen password delivery**: Both Face ID and Fingerprint unlock reuse Glance's `KeystrokeInjector`, posting events strictly to `com.apple.loginwindow`'s PID (never global HID taps) and re-checking `CGSessionScreenIsLocked` before every character.
- **Touch ID-style limits (`FingerprintPolicy`)**: fingerprints stop being accepted after five wrong fingers, after a restart, and 48 hours after the password was last typed, until the Mac is unlocked with the password.
- **macOS password windows (`SystemPromptCoordinator`, off by default)**: an enrolled finger can answer windows that ask for the Mac password. The process owning the focused field must be Apple-signed and one of the system authentication agents (or the unlock screen of the Passwords app); this is checked again before typing, and the field must keep the keyboard for every key. Web pages and other apps are refused.
- **Sleep/wedge & cancellation protection**: Arms ControlVault 3 / `libfprint` readers only for bounded lock/wake windows and cleanly cancels (`SIGTERM → 0x68/0x04` on CV3; `GCancellable` watchdog in `fp_tool`) on sleep/unlock without resetting USB hubs.
- **Cryptographically verified remote app updater (`UpdaterController`)**: Checks GitHub Releases over HTTPS (`api.github.com` / `github.com` / `objects.githubusercontent.com` host allowlist), enforces SHA-256 verification against `checksums.txt` (+ GitHub asset `digest` when present), rejects escaping symlinks, checks `Info.plist` + `codesign --verify --deep --strict`, and swaps the `.app` bundle atomically with rollback while preserving your enrolled face/fingerprint stores.

---

## Supported Hardware & Tested Models

| Feature / Hardware | Supported IDs / Streams | Notes |
|---|---|---|
| **Windows Hello IR Cameras** | Any unclaimed UVC `L8` / `Y800` / `GREY` / `Y16` or MS IR XU `{0f3f95dc-2632-4c4e-92c9-a04782f43bc8}` (e.g. `0BDA:58FD`, HP 840 G6, ThinkPad/Dell/XPS) | Auto-discovered by `ir_capture --scan`; RGB fallback when unavailable or in clamshell mode. |
| **Broadcom ControlVault 3 / 3+ Touch ID** | `0A5C:5840`–`5845`, `5864`–`5867` (Dell Latitude 5300/5400/5531/7300/7400, Precision, etc.) | Hardware-tested on `0a5c:5843` (`sudo` + Lock Screen); includes host-timestamp interrupt sync (`0x05`). |
| **266 USB Sensors (`fp_tool` / `libfprint`)** | Synaptics (`06CB`), Goodix MOC (`27C6`), ELAN (`04F3`), Egis (`1C7A`), FPC (`10A5`), FocalTech (`2808`), Realtek (`0BDA`/`2541`/`3274`), Microarray, UPEK, AuthenTec, Validity, DigitalPersona, NextBiometrics, SecuGen, Veridicom | Compiled & fail-closed security-suite verified via relocatable `libfprint-2.2.dylib` (31 drivers); awaiting community hardware reports on non-CV3 laptops. |
| **Explicitly Unsupported (Fail Closed)** | ControlVault 1/2 (`0A5C:580x`/`583x`), closed Goodix TLS (`27C6:55B4`/`538D`), Validity `138A:0090`/`0097`, SPI/I2C `elanspi` | Classified in `scan`; relies on closed Windows firmware blobs or non-USB buses. |

---

## Built-In On-Device USB Sensor Checkers

- **Inside Glance UI**:
  - **Camera / IR Checker**: **Glance → Settings → Camera → Scan USB**
  - **Fingerprint Checker**: **Glance → Settings → Fingerprint → Scan USB**
- **In Terminal / Finder**:
  Run `./Check-USB-IR-Sensor.command` (checks BOTH IR cameras and Fingerprint readers), or run directly:
  ```bash
  /Applications/Glance.app/Contents/Resources/MacFaceID/ir_capture --scan
  /Applications/Glance.app/Contents/Resources/MacFaceID/cvfp_tool scan
  /Applications/Glance.app/Contents/Resources/MacFaceID/fp_tool scan
  ```

---

## Installation

### Option 1: Homebrew (Recommended)

```bash
brew tap sukrutmannari/hackintosh https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support
brew trust sukrutmannari/hackintosh

# Full Glance.app suite (+ ir_capture, cvfp_tool, and fp_tool in PATH)
brew install --cask --no-quarantine sukrutmannari/hackintosh/glance-ir

# Or standalone CLI tools only:
brew install sukrutmannari/hackintosh/ir-capture
brew install sukrutmannari/hackintosh/cvfp-tool
```

### Option 2: Prebuilt Release (`.dmg` / `.zip`)

1. Download **`Glance-Hackintosh-IR-v2.5.1-Intel.dmg`** or **`.zip`** from **[GitHub Releases](https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support/releases/latest)** *(future releases update right inside **Glance → Settings → About → Check** or the menu bar)* .
2. Drag **`Glance.app`** into `/Applications` and strip the quarantine flag (prebuilt releases are ad-hoc signed):
   ```bash
   xattr -cr /Applications/Glance.app
   ```
3. Ensure your OpenCore USB map (`UTBMap.kext` / `USBMap.kext`) exposes your internal camera & fingerprint `HSxx` ports.
4. Launch **Glance**, grant **Camera** and **Accessibility**, and set up **Face** (`Settings → Face`) and/or **Touch ID** (`Settings → Fingerprint`).

### Optional: Hardened `sudo` Biometrics (`/etc/pam.d/sudo_local`)

Run `Install-PAM-Sudo.command` or install either module from Terminal:

```bash
# Windows Hello IR / Face ID sudo PAM
sudo bash /Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_pam.sh

# Hardened Multi-Vendor Fingerprint sudo PAM (root-owned binaries + 0600 stores)
sudo bash /Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_cvfp_pam.sh
```

*(Whenever you add, pause, or delete fingerprints in Glance, re-run with `--sync-only` so `sudo` updates its root-owned allowlist:)*
```bash
sudo bash /Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_cvfp_pam.sh --sync-only
```

---

## Building From Source

```bash
git clone https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support.git
cd Hackintosh-Windows-Hello-Support

# Prerequisites: Xcode Command Line Tools + brew install libusb openssl@3
bash MacFaceID/install.sh
bash build_glance_direct.sh --recompile --adhoc

# Optional clean redistributable .dmg / .zip in releases/
bash build_hackintosh_release.sh --adhoc
```

---

## Contributors & License

Released under the [MIT License](LICENSE). Copyright (c) 2026 Sukrut Mannari.
Portions derived from [Glance](https://github.com/jonnyoo/glance) (Jonathan Zhou), [controlvault3-fingerprint](https://github.com/Amossella/controlvault3-fingerprint) (Amos Lobianco & ETH-4711), and [libfprint](https://gitlab.freedesktop.org/libfprint/libfprint) (`LGPL-2.1+`). See [CONTRIBUTORS.md](CONTRIBUTORS.md).
