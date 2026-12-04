cask "sangi" do
  version "1.0.0"
  sha256 "REPLACE_WITH_RELEASE_ZIP_SHA256"

  url "https://github.com/TheSecondComing123/sangi/releases/download/v#{version}/Sangi-#{version}-arm64.zip"
  name "Sangi"
  desc "Keyboard-first calculator"
  homepage "https://github.com/TheSecondComing123/sangi"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "Sangi.app"

  zap trash: [
    "~/Library/Application Support/Sangi",
    "~/Library/Preferences/io.github.thesecondcoming123.Sangi.plist",
  ]
end
