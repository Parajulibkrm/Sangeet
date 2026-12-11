cask "sangeet" do
  version "0.5.1"
  sha256 "7f138a63dde50cb9bd858d4c0285712028f82c3e1d225ae75117db36fa28cf71"

  url "https://github.com/Parajulibkrm/Sangeet/releases/download/v#{version}/Sangeet-#{version}.dmg"
  name "Sangeet"
  desc "Pure-native YouTube Music & YouTube player"
  homepage "https://sangeet.bikram.io"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sequoia"

  app "Sangeet.app"

  zap trash: [
    "~/Library/Application Support/Sangeet",
    "~/Library/Caches/com.sangeet.imagecache",
    "~/Library/Caches/com.sangeet.trackcache",
    "~/Library/Caches/Sangeet",
    "~/Library/Preferences/com.sangeet.app.plist",
    "~/Library/Preferences/io.veez.sangeet.plist",
  ]
end
