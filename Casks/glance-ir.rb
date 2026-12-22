# frozen_string_literal: true

cask "glance-ir" do
  version "2.3.1"
  sha256 "9e72926de7562b846f6d885a32b7133f932de0e9178f88140e2f4c4b526e4b16"

  url "https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support/releases/download/v#{version}/Glance-Hackintosh-IR-v#{version}-Intel.dmg"
  name "Glance V2 (Windows Hello IR)"
  desc "Windows Hello IR face unlock & sudo Face ID for Intel Hackintoshes"
  homepage "https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support"

  depends_on arch: :x86_64
  depends_on macos: ">= :sequoia"

  app "Glance.app"
  binary "#{appdir}/Glance.app/Contents/Resources/MacFaceID/ir_capture"

  zap trash: [
    "~/.macfaceid/config.json",
    "~/.macfaceid/ir_device.json",
    "~/Library/Preferences/com.sukrutmannari.glance.plist",
  ]

  caveats <<~EOS
    Glance.app is ad-hoc signed. To avoid macOS quarantine prompts, install with:
      brew install --cask --no-quarantine sukrutmannari/hackintosh/glance-ir
    Or clear quarantine manually after install:
      xattr -cr #{appdir}/Glance.app

    Scan your USB IR sensor in Glance -> Settings -> Camera -> Scan USB, or run:
      ir_capture --scan

    Optional sudo Face ID:
      sudo bash #{appdir}/Glance.app/Contents/Resources/MacFaceID/pam/install_pam.sh
  EOS
end
