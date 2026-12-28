class Mountly < Formula
  desc "Mount remote storage in Finder from the macOS menu bar"
  homepage "https://github.com/thiagomiranda3/Mountly"
  license "MIT"
  head "https://github.com/thiagomiranda3/Mountly.git", branch: "main"

  depends_on xcode: ["27.0", :build]
  depends_on "curl"
  depends_on :macos

  def install
    ENV["HOMEBREW_PREFIX"] = HOMEBREW_PREFIX.to_s
    ENV["CLANG_MODULE_CACHE_PATH"] = buildpath/".build/ModuleCache"
    system "scripts/build.sh"
    prefix.install "dist/.build.noindex/Mountly.app"
    (bin/"mountly").write <<~SH
      #!/bin/bash
      exec /usr/bin/open "#{opt_prefix}/Mountly.app"
    SH
  end

  test do
    system "/usr/bin/codesign", "--verify", "--deep", "--strict", prefix/"Mountly.app"
    assert_equal "true", shell_output("/usr/bin/plutil -extract LSUIElement raw #{prefix}/Mountly.app/Contents/Info.plist").strip
  end
end
