<h1 align="center">
  <br>
  Hackintosh Windows Hello IR Support
  <br>
</h1>

<h3 align="center">Windows Hello IR lock-screen unlock &amp; <code>sudo</code> Face ID for Intel Hackintoshes — powered by Glance V2 + a built-in USB IR Sensor Checker</h3>

<p align="center">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-blue.svg"></a>
  <img alt="Platform: macOS 15+" src="https://img.shields.io/badge/macOS-15%2B%20(x86__64)-lightgrey.svg">
  <img alt="No Kexts Required" src="https://img.shields.io/badge/Drivers-User--Space%20USB%20(No%20Kexts)-brightgreen.svg">
</p>

---

**Hackintosh-Windows-Hello-Support** brings Windows Hello infrared (IR) facial recognition to Intel Hackintosh laptops and desktops on **macOS 15 Sequoia and newer** — **with zero kernel extensions, zero EFI edits, and without breaking your normal RGB webcam.**

It packages **Glance V2** (based on Jonathan Zhou's MIT-licensed [Glance](https://github.com/jonnyoo/glance)) together with a universal user-space USB UVC IR capture helper (`ir_capture`), an **on-device USB IR Sensor Checker** right inside Glance, OpenCV YuNet + SFace multi-face enrollment, and an optional **`sudo` PAM module** (`pam_face.so`).

---

## Why Windows Hello IR Fails Stock on macOS (And How This Works)

Most Windows laptop webcams (Dell Latitude/XPS, ThinkPad, HP EliteBook/Spectre, etc.) are composite USB Video Class (UVC) devices with two separate streams:

1. **`VC IF#0 → VS IF#1` (RGB Webcam)**: `YUY2` / `NV12` / `MJPG` stream claimed by macOS `UVCAssistant` for FaceTime and Photo Booth.
2. **`VC IF#2 → VS IF#3` (Windows Hello IR)**: Monochrome `L8` / `Y800` / `GREY` stream (often paired with Microsoft IR Extension Unit `0f3f95dc-2632-4c4e-92c9-a04782f43bc8`).

macOS `UVCAssistant` skips the secondary IR VideoStreaming interface and leaves it **unclaimed**. Because that interface is unclaimed by macOS, Glance's statically linked user-space helper (`ir_capture`, built with `libusb-1.0` + Apple `IOKit`/`CoreFoundation`) can:

- Dynamically scan all USB buses and parse UVC 1.0/1.1/1.5 descriptors to find the unclaimed IR camera interface, endpoint, format GUID, resolution, FPS, and Microsoft IR Extension Unit.
- Negotiate UVC `VS_PROBE`/`VS_COMMIT`, start isochronous transfers, pulse the IR emitter (when present), and lock onto the brighter IR-lit strobe `fid` phase.
- Work in the dark with screen Edge Light suppressed automatically when IR is active, while falling back automatically to the standard RGB webcam in clamshell mode or on non-IR systems.

### Architecture

```mermaid
flowchart LR
    CAM["USB Combo Webcam\n(UVC 1.0 / 1.1 / 1.5)"] -->|"VC IF#0 / VS IF#1 (YUY2/MJPG)"| UVC["macOS UVCAssistant\n(Photo Booth / FaceTime / RGB Fallback)"]
    CAM -->|"VC IF#2 / VS IF#3 (L8 / Y800 / IR XU)"| USB["ir_capture (Static libusb + IOKit)\nUser-Space Strobe Lock (~0.27s)"]
    USB -->|"IRF1 Frames"| WORKER["Warm YuNet + SFace Worker\n(verify_worker.py / face_verify_core.py)"]
    UVC -->|"Clamshell / Fallback"| WORKER
    WORKER -->|"Lock Screen (~0.47s)"| GLANCE["Glance.app\n(CGEvent -> loginwindow PID)"]
    WORKER -->|"Terminal sudo"| PAM["pam_face.so\n(/etc/pam.d/sudo_local)"]
```

---

## Supported Hardware & Tested Models

Any USB UVC camera exposing an unclaimed grayscale/IR stream (`L8`, `Y800`, `GREY`, `Y16`, or secondary `NV12`/`YUY2` paired with Microsoft IR Extension Unit `{0f3f95dc-2632-4c4e-92c9-a04782f43bc8}`) is discovered automatically at runtime — no hardcoded VID/PID edits required.

| Machine / Hardware | macOS Tested | USB VID:PID & Interface | Sensor Specs | Status |
|---|---|---|---|---|
| **Dell Latitude 5300 2-in-1** (`Integrated_Webcam_HD`) | macOS 26.x / 15+ (OpenCore) | `0BDA:58FD` (`VC IF#2 → VS IF#3`, `EP 0x82`, `XU #10`) | `L8` `640×360 @ 15fps` | Verified (`IR_READY` + `sudo` PAM) |
| **HP EliteBook 840 G6** | macOS 26.7.4 Tahoe | Composite internal UVC IR + RGB | Windows Hello IR | Community-reported working alongside RGB kext |
| **Other Intel Hackintoshes (ThinkPad / Latitude / XPS / EliteBook / External IR)** | macOS 15+ | Auto-discovered via `ir_capture --scan` | `L8`, `Y800`, `GREY`, `NV12`, `YUY2` | Run **Settings → Camera → Scan USB** and open an issue/PR with **Copy Report** |

---

## Built-In On-Device USB IR Sensor Checker

Every copy of Glance includes an **on-device USB IR Sensor Checker** so anyone can inspect where their IR sensor sits on USB — no hardcoding required:

- **In the Glance UI**: Open **Glance → Settings → Camera → USB IR Sensor Checker** and click **Scan USB**.
  - Inspects all UVC camera streams across your USB buses (`VID:PID`, port path, `VC IF → VS IF`, endpoint, format/GUID, resolution/FPS, IR Extension Unit).
  - Labels each stream **`IR Ready`** (unclaimed by macOS and usable in user space), **`Busy`**, or **`RGB Webcam`**.
  - Lets you click **Use** to pin a specific sensor (`~/.macfaceid/ir_device.json`), **Auto** to reset, or **Copy Report** to copy diagnostics for troubleshooting.
- **In Terminal / Finder**:
  - Run `./Check-USB-IR-Sensor.command`, or directly after installing `Glance.app`:
    ```bash
    /Applications/Glance.app/Contents/Resources/MacFaceID/ir_capture --scan
    ```

---

## Features

| Feature | Details |
|---|---|
| **Windows Hello IR Unlock** | Uses the hardware IR emitter + monochrome IR stream on supported laptops, with automatic RGB fallback. |
| **USB IR Sensor Checker** | Built directly into Glance (`Settings → Camera`) and `ir_capture --scan` / `--scan-json`. |
| **Multi-Face & Dual-Sensor Profiles** | Enroll multiple faces (`Settings → Your Face → +`) tagged as **Windows Hello IR** or **RGB Webcam**. |
| **`sudo` Face ID (`pam_face.so`)** | Optional PAM module in `MacFaceID/pam/` that authenticates `sudo` via `/etc/pam.d/sudo_local`. |
| **On-Device & Offline** | OpenCV YuNet + SFace embeddings in `~/.macfaceid/templates` and Core ML ArcFace run 100% locally. |
| **Zero Kexts / Zero EFI Edits** | Runs entirely in macOS user space on Intel (`x86_64`) Hackintoshes (macOS 15+). |

---

## Installation

### Option 1: Homebrew (Recommended)

Tap this repository directly and install the app cask (or just the standalone CLI scanner formula):

```bash
brew tap sukrutmannari/hackintosh https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support
brew trust sukrutmannari/hackintosh

# Install Glance.app (+ ir_capture in PATH), bypassing quarantine for ad-hoc builds
brew install --cask --no-quarantine sukrutmannari/hackintosh/glance-ir

# Or install only the standalone USB IR scanner / capture CLI
brew install sukrutmannari/hackintosh/ir-capture
```

### Option 2: Prebuilt Release (`.dmg` / `.zip`)

1. Download **`Glance-Hackintosh-IR-v2.3.1-Intel.dmg`** or **`.zip`** from **[GitHub Releases](https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support/releases/latest)**.
2. Drag **`Glance.app`** into `/Applications`.
3. Remove the macOS quarantine attribute before first launch (prebuilt releases are ad-hoc signed):
   ```bash
   xattr -cr /Applications/Glance.app
   ```
4. Ensure your Hackintosh OpenCore USB port map (`UTBMap.kext` / `USBMap.kext`) maps the internal webcam's `HSxx` USB port.
5. Open **Glance**, grant **Camera** and **Accessibility**, and run **Settings → Camera → Scan USB** to verify your IR sensor shows **`IR Ready`**.
6. Go to **Settings → Your Face → `+`** and enroll using **Windows Hello IR** (recommended for best dark-room accuracy).

### Optional: Enable `sudo` Face Unlock

Run `Install-PAM-Sudo.command` from the release download or from Terminal after installing `Glance.app`:

```bash
sudo bash /Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_pam.sh
```

Then open a new Terminal tab and test `sudo -v`. Your Glance sensor settings (`~/.macfaceid/config.json` & `~/.macfaceid/ir_device.json`) apply automatically to `sudo` as well.

---

## Building From Source

### Prerequisites
- macOS 15+ (Intel `x86_64`)
- Xcode Command Line Tools (`xcode-select --install`)
- [Homebrew](https://brew.sh) `libusb` (`brew install libusb`) — required for building `MacFaceID/ir_capture`
- Python 3 (`python3`) + OpenCV/NumPy for `MacFaceID` scripts (`bash MacFaceID/install.sh`)

### Build Commands

```bash
git clone https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support.git
cd Hackintosh-Windows-Hello-Support

# 1. Setup MacFaceID Python runtime/venv & download YuNet/SFace ONNX models
bash MacFaceID/install.sh

# 2. Check your USB IR camera hardware directly
bash Check-USB-IR-Sensor.command

# 3. Compile Glance.app (ad-hoc signed, self-contained Swift + CLT build)
bash build_glance_direct.sh --recompile --adhoc

# 4. Optional: Build clean redistributable .dmg / .zip in releases/
bash build_hackintosh_release.sh
```

---

## Privacy & Security Notice

- Standard laptop Windows Hello IR cameras provide 2D monochrome intensity frames, not iPhone TrueDepth 3D structured light.
- Lock-screen unlock works by typing your locally encrypted macOS password through Accessibility once an unlocked session verifies your face. Pre-boot FileVault unlock still requires your password.
- Treat this as a convenience unlock tool rather than hardware-enforced Touch ID / TrueDepth security. All face templates, camera frames, and credentials stay strictly on-device.

---

## Contributors

- **[Sukrut Mannari](https://github.com/SukrutMannari)** ([sukrutmannari.com](https://sukrutmannari.com/)) — Creator, Windows Hello UVC IR capture (`ir_capture.c`), on-device USB IR sensor checker, warm Glance V2 multi-face & PAM `sudo` integration, Homebrew tap, and Hackintosh packaging.

Full attribution and upstream open-source acknowledgements live in [CONTRIBUTORS.md](CONTRIBUTORS.md).

## License

Released under the [MIT License](LICENSE).
Copyright (c) 2026 Sukrut Mannari · Portions derived from [Glance](https://github.com/jonnyoo/glance) (Copyright (c) 2026 Jonathan Zhou).
