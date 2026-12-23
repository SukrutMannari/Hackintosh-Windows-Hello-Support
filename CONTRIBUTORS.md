# Contributors

## Maintainer & Lead Contributor
- **Sukrut Mannari** ([@SukrutMannari](https://github.com/SukrutMannari))
  - Universal user-space USB UVC Windows Hello IR driver & strobe frame synchronizer (`MacFaceID/ir_capture.c`)
  - Hardened Broadcom ControlVault 3/3+ (`0a5c:5840`–`5845`, `5864`–`5867`) static fingerprint engine, timestamp host-event sync, and multi-vendor USB fingerprint checker (`MacFaceID/cvfp_tool.c`)
  - Multi-vendor USB Touch ID engine (`MacFaceID/fp_tool.c`) powered by self-contained relocatable macOS `libfprint-2.2.dylib` (`MacFaceID/fp_vendor/`, 266 USB sensors across 31 drivers)
  - Glance V2 biometrics integration (Windows Hello IR + Multi-Vendor USB Touch ID UI/coordinators, SHA-256 verified remote updater, multi-face & multi-finger profiles, `loginwindow`-only CGEvent delivery, strict `0600` stores)
  - Hardened `sudo` PAM biometric modules & installers (`MacFaceID/pam/pam_face.c`, `MacFaceID/pam/pam_cvfp.c`)
  - Command-Line-Tools direct build and redistributable Hackintosh release packager (`build_glance_direct.sh`, `build_hackintosh_release.sh`)
  - Homebrew Cask & Formulas (`Casks/glance-ir.rb`, `Formula/ir-capture.rb`, `Formula/cvfp-tool.rb`)

## Upstream & Open-Source Acknowledgements
- **[Glance](https://github.com/jonnyoo/glance)** by Jonathan Zhou — Original macOS Face ID app architecture, notch/island animations, Keychain session model, and UI components (MIT License)
- **[controlvault3-fingerprint](https://github.com/Amossella/controlvault3-fingerprint)** by Amos Lobianco & ETH-4711 — Broadcom BCM58200 / ControlVault 3 ECDH P-256 + AES-CBC + HMAC-SHA256 secure-channel protocol discovery & macOS/Linux port (MIT License)
- **[libfprint](https://gitlab.freedesktop.org/libfprint/libfprint)** — Open-source multi-vendor fingerprint driver & image-processing library ([LGPL-2.1+](MacFaceID/fp_vendor/LGPL-2.1-NOTICE.txt))
- **[controlvault-fingerprint-passkey-toolkit](https://github.com/GrecAndrei/controlvault-fingerprint-passkey-toolkit)** — `CV_GET_HOST_TIMESTAMP_INTERRUPT` (interrupt type `5` / control request `0x40:0x0d`) compatibility fix for Latitude 7400 / newer Citadel firmware
- **[OpenCV Zoo](https://github.com/opencv/opencv_zoo)** / **[InsightFace](https://github.com/deepinsight/insightface)** — YuNet face detection, SFace, and ArcFace embeddings
- **[libusb](https://libusb.info/)** & **[OpenSSL](https://www.openssl.org/)**
- **[The Boring Notch](https://github.com/TheBoredTeam/boring.notch)** & **[Alcove](https://tryalcove.com)** — Notch/Dynamic Island inspiration and physics

## Betterlife 347d fingerprint drivers (`MacFaceID/fp_betterlife`)

- [huellero project](https://github.com/Light-log/betterlife-347d-0304-fingerprint-linux): `347d:0304` protocol reverse engineering, SM2/SM3/SM4 channel (LGPL-2.1-or-later)
- [Rubén García Sánchez (arqueon)](https://github.com/arqueon/betterlife-347d-libfprint): `347d:0302` Match-on-Chip driver, protocol hardening (LGPL-2.1-or-later)
- Matthieu Charette, Natasha England-Elbro, Timur Mangliev: SIGFM matcher (LGPL-2.1-or-later)
- OpenCV contributors: SIFT implementation that `sift_lite.c` is ported from (Apache-2.0)
