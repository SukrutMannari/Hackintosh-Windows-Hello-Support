# frozen_string_literal: true

# User-space USB UVC Windows Hello IR scanner and frame capture helper for macOS.
class IrCapture < Formula
  desc "User-space USB UVC Windows Hello IR scanner and capture helper for macOS"
  homepage "https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support"
  url "https://github.com/SukrutMannari/Hackintosh-Windows-Hello-Support/archive/refs/tags/v2.5.1.tar.gz"
  sha256 "bacafc14ca430319e6ea2855f1c56d917df03d0867fb8236fe614671057530b5"
  license "MIT"

  depends_on "libusb"
  depends_on :macos

  def install
    libusb = Formula["libusb"]
    system ENV.cc, "-O2", "-Wall", "-Wextra",
           "-I#{libusb.opt_include}/libusb-1.0",
           "MacFaceID/ir_capture.c",
           "#{libusb.opt_lib}/libusb-1.0.a",
           "-framework", "IOKit",
           "-framework", "CoreFoundation",
           "-framework", "Security",
           "-lobjc",
           "-o", "ir_capture"
    bin.install "ir_capture"
  end

  test do
    output = shell_output("#{bin}/ir_capture --scan")
    assert_match "Glance USB IR Sensor Checker", output
  end
end
