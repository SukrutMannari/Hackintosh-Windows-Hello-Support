# frozen_string_literal: true

# Hardened user-space Broadcom ControlVault 3/3+ Touch ID engine & USB fingerprint scanner for macOS.
class CvfpTool < Formula
  desc "Hardened ControlVault 3/3+ Touch ID engine & USB fingerprint scanner"
  homepage "https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support"
  url "https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support/archive/refs/tags/v2.5.1.tar.gz"
  sha256 "bacafc14ca430319e6ea2855f1c56d917df03d0867fb8236fe614671057530b5"
  license "MIT"

  depends_on "libusb"
  depends_on :macos
  depends_on "openssl@3"

  def install
    libusb = Formula["libusb"]
    openssl = Formula["openssl@3"]
    system ENV.cc, "-O2", "-Wall", "-Wextra", "-Werror",
           "-I#{libusb.opt_include}/libusb-1.0",
           "-I#{openssl.opt_include}",
           "MacFaceID/cvfp_tool.c",
           "#{libusb.opt_lib}/libusb-1.0.a",
           "#{openssl.opt_lib}/libcrypto.a",
           "-framework", "IOKit",
           "-framework", "CoreFoundation",
           "-framework", "Security",
           "-lobjc",
           "-o", "cvfp_tool"
    bin.install "cvfp_tool"
  end

  test do
    scan_out = shell_output("#{bin}/cvfp_tool scan --json")
    assert_match "supportedCount", scan_out
    verify_out = shell_output("#{bin}/cvfp_tool verify --json", 2)
    assert_match "Missing --store path", verify_out
  end
end
