# Homebrew formula template (build-from-source) for a personal tap.
#
# Usage once published:
#   brew tap <you>/tap
#   brew install vmixer
#
# Replace the homepage/url/sha256 with your published source tarball before use. Building
# from source side-steps the notarization/stapling limits of a bare CLI binary; the user
# grants their terminal the audio/mic permission (see the project README).
class Vmixer < Formula
  desc "CLI virtual audio mixer for macOS (capture system audio + mic, mix, record, monitor)"
  homepage "https://github.com/CHANGEME/virtualMixer"
  url "https://github.com/CHANGEME/virtualMixer/archive/refs/tags/v0.1.0.tar.gz"
  sha256 "CHANGEME"
  license "MIT"

  depends_on xcode: ["15.3", :build]
  depends_on macos: :sonoma   # requires macOS 14.4+ at runtime

  def install
    cd "macos" do
      system "swift", "build", "--disable-sandbox", "-c", "release"
      bin.install ".build/release/vmixer"
    end
  end

  test do
    # `devices` needs no permissions and exits 0.
    system "#{bin}/vmixer", "devices"
  end
end
