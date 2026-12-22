# frozen_string_literal: true

cask "glance-ir" do
  version "2.5.1"
  sha256 "5b332e25148daf5b8527d2da351db51396bc449987610e898d683868245aa699"

  url "https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support/releases/download/v#{version}/Glance-Hackintosh-IR-v#{version}-Intel.dmg"
  name "Glance V2 (Windows Hello IR + Multi-Vendor Touch ID)"
  desc "Windows Hello IR & Multi-Vendor Touch ID for Intel Hackintoshes"
  homepage "https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support"

  depends_on arch: :x86_64
  depends_on macos: :sequoia

  app "Glance.app"
  binary "#{appdir}/Glance.app/Contents/Resources/MacFaceID/ir_capture"
  binary "#{appdir}/Glance.app/Contents/Resources/MacFaceID/cvfp_tool"
  binary "#{appdir}/Glance.app/Contents/Resources/MacFaceID/fp_tool"

  zap trash: [
    "~/.macfaceid/config.json",
    "~/.macfaceid/ir_device.json",
    "~/Library/Application Support/Glance/fingerprints",
    "~/Library/Preferences/com.sukrutmannari.glance.plist",
  ]

  caveats <<~EOS
    Glance.app is ad-hoc signed. To avoid macOS quarantine prompts, install with:
      brew install --cask --no-quarantine sukrutmannari/hackintosh/glance-ir
    Or clear quarantine manually after install:
      xattr -cr #{appdir}/Glance.app

    Scan your USB sensors in Glance -> Settings -> Camera / Fingerprint, or run:
      ir_capture --scan
      cvfp_tool scan
      fp_tool scan

    Optional sudo Face ID:
      sudo bash #{appdir}/Glance.app/Contents/Resources/MacFaceID/pam/install_pam.sh

    Optional hardened sudo ControlVault 3 Touch ID:
      sudo bash #{appdir}/Glance.app/Contents/Resources/MacFaceID/pam/install_cvfp_pam.sh
  EOS
end
