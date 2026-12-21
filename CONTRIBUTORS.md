# Contributors

## Maintainer & Lead Contributor
- **Sukrut Mannari** ([@SukrutMannari](https://github.com/SukrutMannari))
  - Universal user-space USB UVC Windows Hello IR driver & strobe frame synchronizer (`MacFaceID/ir_capture.c`)
  - On-device USB IR Sensor Checker (CLI `--scan` / `--scan-json` & Glance `Settings → Camera` interactive scanner)
  - Glance V2 biometrics integration (multi-face profiles, IR/RGB fallback pipeline, OpenCV YuNet + SFace, Edge Light suppression)
  - `sudo` PAM biometric module & installer (`MacFaceID/pam/pam_face.c`, `MacFaceID/pam/install_pam.sh`)
  - Command-Line-Tools direct build and redistributable Hackintosh release packager (`build_glance_direct.sh`, `build_hackintosh_release.sh`)

## Upstream & Open-Source Acknowledgements
- **[Glance](https://github.com/jonnyoo/glance)** by Jonathan Zhou — Original macOS Face ID app architecture, notch/island animations, Keychain + Touch ID session model, and UI components (MIT License)
- **[OpenCV Zoo](https://github.com/opencv/opencv_zoo)** / **[InsightFace](https://github.com/deepinsight/insightface)** — YuNet face detection, SFace, and ArcFace embeddings
- **[libusb](https://libusb.info/)** — User-space USB control & isochronous transfers
- **[The Boring Notch](https://github.com/TheBoredTeam/boring.notch)** & **[Alcove](https://tryalcove.com)** — Notch/Dynamic Island inspiration and physics
