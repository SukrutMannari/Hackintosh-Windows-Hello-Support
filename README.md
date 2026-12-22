<h1 align="center">
  <br>
  Hackintosh Windows Hello IR &amp; ControlVault 3 Biometrics
  <br>
</h1>

<h3 align="center">Windows Hello IR face unlock, Broadcom ControlVault 3/3+ Touch ID, and hardened <code>sudo</code> PAM for Intel Hackintoshes — powered by Glance V2 + built-in USB hardware checkers</h3>

<p align="center">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-blue.svg"></a>
  <img alt="Platform: macOS 15+" src="https://img.shields.io/badge/macOS-15%2B%20(x86__64)-lightgrey.svg">
  <img alt="No Kexts Required" src="https://img.shields.io/badge/Drivers-User--Space%20USB%20(No%20Kexts)-brightgreen.svg">
</p>

---

**Hackintosh-Windows-Hello-Support** brings **Windows Hello infrared (IR) facial recognition** and **Broadcom ControlVault 3 / 3+ Touch ID** to Intel Hackintosh laptops and desktops on **macOS 15 Sequoia and newer** — **with zero kernel extensions, zero EFI edits, and strict fail-closed security.**

It packages **Glance V2** (based on Jonathan Zhou's MIT-licensed [Glance](https://github.com/jonnyoo/glance)) together with:
- **`ir_capture`** — static user-space USB UVC Windows Hello IR capture engine + on-device USB IR sensor checker
- **`cvfp_tool`** — static user-space Broadcom ControlVault 3/3+ (`0a5c:5840`–`5845`) ECDH P-256 + AES-128-CBC + HMAC-SHA256 fingerprint engine + multi-vendor USB fingerprint checker
- **`pam_face.so` & hardened `pam_cvfp.so`** — optional `sudo` PAM biometric authentication via `/etc/pam.d/sudo_local`

---

## How Both Biometrics Work in User Space (No Kexts / No EFI Changes)

### 1. Windows Hello IR Camera (`ir_capture`)
Most Windows laptop webcams expose two UVC streams: RGB (`IF#0 → IF#1`, claimed by macOS `UVCAssistant` for FaceTime/Photo Booth) and monochrome IR (`IF#2 → IF#3`, left unclaimed). Glance's static `ir_capture` (`libusb-1.0` + `IOKit`) locks onto IR-lit strobe frames directly in user space, automatically falling back to RGB in clamshell mode or on non-IR webcams.

### 2. Broadcom ControlVault 3 / 3+ Touch ID (`cvfp_tool`)
Dell Latitude / Precision laptops equipped with Broadcom BCM58200 / Citadel (`VID 0x0A5C`, `PID 0x5840`–`0x5845`) leave USB Interface 0 unclaimed on macOS. Glance's static `cvfp_tool` (`libusb-1.0` + static OpenSSL `libcrypto`) runs an ephemeral ECDH P-256 key agreement + AES-128-CBC + HMAC-SHA256 channel, including interrupt-type-5 host-timestamp synchronization (`0x05 → 0x40/0x0d`) needed on Dell Latitude 7400 / newer firmware revisions.

### Architecture

```mermaid
flowchart LR
    CAM["USB Combo Webcam\n(UVC 1.0 / 1.1 / 1.5)"] -->|"IF#2/IF#3 (IR) or UVC Fallback"| WORKER["YuNet + SFace Worker"]
    CV3["Broadcom ControlVault 3/3+\n(0a5c:5840-5845)"] -->|"ECDH P-256 + AES-CBC + HMAC-SHA256"| CVFP["cvfp_tool (Static libusb + libcrypto)"]
    WORKER -->|"Match -> loginwindow PID ONLY"| GLANCE["Glance.app\n(Keychain AES-GCM + CGSession Lock Check)"]
    CVFP -->|"Allowlisted Handle Match (0x2F/0x73)"| GLANCE
    WORKER -->|"sudo Face ID"| PAMF["pam_face.so"]
    CVFP -->|"sudo Touch ID (Root-Owned Store 0600)"| PAMC["pam_cvfp.so"]
```

---

## Hardened Security Architecture

- **No wildcard fingerprint fallback**: `cvfp_tool verify` strictly requires an explicit enrolled `handle` (`0x2F`) or 20-byte `templateId` (`0x73`) in your `0600` allowlist store, and verifies the matched handle returned by the chip is in that allowlist. Removing or pausing a finger blocks it immediately even if ControlVault flash retains the slot.
- **Honest fail-closed hardware detection**: `cvfp_tool scan` detects third-party sensors (Synaptics `06CB`, Goodix `27C6`, ELAN `04F3`, Validity `138A`, Egis `1C7A`, etc.) and older ControlVault 1/2 (`0a5c:580x` / `583x`) and explicitly classifies them as unsupported — never spoofing or bypassing verification.
- **Hardened `sudo` PAM (`pam_cvfp.so`)**: Never executes Python, writable scripts, or user-owned sockets as `root`. Validates root-owned (`0755`) `/usr/local/libexec/glance/cvfp_tool` and root-owned (`0600` inside `0700`) `/Library/Application Support/Glance/pam_fp/<user>.json`, scrubbing the child environment (`PATH=/usr/bin:/bin`, `HOME=/var/empty`).
- **Safe lock-screen password delivery**: Both Face ID and Fingerprint unlock reuse Glance's `KeystrokeInjector`, posting events strictly to `com.apple.loginwindow`'s PID (never global HID taps) and re-checking `CGSessionScreenIsLocked` before every character.
- **BCM58200 sleep/wedge protection**: Arms ControlVault 3 only for bounded lock/wake windows and cleanly cancels (`SIGTERM → 0x68/0x04`) on sleep/unlock without issuing `libusb_reset_device()`.

---

## Supported Hardware & Tested Models

| Feature / Hardware | Supported IDs / Streams | Notes |
|---|---|---|
| **Windows Hello IR Cameras** | Any unclaimed UVC `L8` / `Y800` / `GREY` / `Y16` or MS IR XU `{0f3f95dc-2632-4c4e-92c9-a04782f43bc8}` (e.g. `0BDA:58FD`, HP 840 G6, ThinkPad/Dell/XPS) | Auto-discovered by `ir_capture --scan`; RGB fallback when unavailable or in clamshell mode. |
| **Broadcom ControlVault 3 / 3+ Touch ID** | `0A5C:5840`, `5841`, `5842`, `5843`, `5844`, `5845` (Dell Latitude 5300/5400/5531/7300/7400, Precision 7750, etc.) | Tested on `0a5c:5843` (`sudo` + Lock Screen); includes host-timestamp interrupt sync (`0x05`). |
| **ControlVault 1/2 & Synaptics/Goodix/ELAN/Validity** | `0A5C:580x`/`583x`, `06CB:*`, `27C6:*`, `04F3:*`, `138A:*`, `1C7A:*` | Identified in `cvfp_tool scan`; **not enabled / fails closed**. |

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
  ```

---

## Installation

### Option 1: Homebrew (Recommended)

```bash
brew tap sukrutmannari/hackintosh https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support
brew trust sukrutmannari/hackintosh

# Full Glance.app suite (+ ir_capture and cvfp_tool in PATH)
brew install --cask --no-quarantine sukrutmannari/hackintosh/glance-ir

# Or standalone CLI tools only:
brew install sukrutmannari/hackintosh/ir-capture
brew install sukrutmannari/hackintosh/cvfp-tool
```

### Option 2: Prebuilt Release (`.dmg` / `.zip`)

1. Download **`Glance-Hackintosh-IR-v2.4.0-Intel.dmg`** or **`.zip`** from **[GitHub Releases](https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support/releases/latest)**.
2. Drag **`Glance.app`** into `/Applications` and strip the quarantine flag (prebuilt releases are ad-hoc signed):
   ```bash
   xattr -cr /Applications/Glance.app
   ```
3. Ensure your OpenCore USB map (`UTBMap.kext` / `USBMap.kext`) exposes your internal camera & ControlVault `HSxx` ports.
4. Launch **Glance**, grant **Camera** and **Accessibility**, and set up **Face** (`Settings → Face`) and/or **ControlVault 3 Touch ID** (`Settings → Fingerprint`).

### Optional: Hardened `sudo` Biometrics (`/etc/pam.d/sudo_local`)

Run `Install-PAM-Sudo.command` or install either module from Terminal:

```bash
# Windows Hello IR / Face ID sudo PAM
sudo bash /Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_pam.sh

# Hardened ControlVault 3 Fingerprint sudo PAM (root-owned binary & 0600 root allowlist)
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
Portions derived from [Glance](https://github.com/jonnyoo/glance) (Jonathan Zhou) and [controlvault3-fingerprint](https://github.com/Amossella/controlvault3-fingerprint) (Amos Lobianco & ETH-4711). See [CONTRIBUTORS.md](CONTRIBUTORS.md).
