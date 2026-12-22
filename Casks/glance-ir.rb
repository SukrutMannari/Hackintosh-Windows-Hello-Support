# frozen_string_literal: true

cask "glance-ir" do
  version "2.4.0"
  sha256 "203b9703157422e6610ccf28bbf57f0b3827d4094068f5f23d38bed10d8e3037"

  url "https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support/releases/download/v#{version}/Glance-Hackintosh-IR-v#{version}-Intel.dmg"
  name "Glance V2 (Windows Hello IR + ControlVault 3)"
  desc "Windows Hello IR face unlock, ControlVault 3 Touch ID & hardened sudo PAM for Intel Hackintoshes"
  homepage "https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support"

  depends_on arch: :x86_64
  depends_on macos: :sequoia

  app "Glance.app"
  binary "#{appdir}/Glance.app/Contents/Resources/MacFaceID/ir_capture"
  binary "#{appdir}/Glance.app/Contents/Resources/MacFaceID/cvfp_tool"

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

    Optional sudo Face ID:
      sudo bash #{appdir}/Glance.app/Contents/Resources/MacFaceID/pam/install_pam.sh

    Optional hardened sudo ControlVault 3 Touch ID:
      sudo bash #{appdir}/Glance.app/Contents/Resources/MacFaceID/pam/install_cvfp_pam.sh
  EOS
end
