# Sangeet Homebrew Cask
#
# The DMG is built locally with Scripts/build-dmg.sh, which writes
# dist/Sangeet-<version>.dmg. Point `url` at a hosted DMG (for example a
# GitHub release asset) when publishing releases, and fill in `sha256`
# with the checksum printed by Scripts/build-dmg.sh.
cask "sangeet" do
  version "0.4.3"
  sha256 :no_check

  name "Sangeet"
  desc "Native macOS YouTube & YouTube Music player"

  depends_on macos: ">= :sequoia"

  app "Sangeet.app"

  zap trash: [
    "~/Library/Application Support/Sangeet",
    "~/Library/Caches/com.sangeet.imagecache",
    "~/Library/Caches/com.sangeet.trackcache",
    "~/Library/Caches/Sangeet",
    "~/Library/Preferences/com.sangeet.app.plist",
  ]
end
