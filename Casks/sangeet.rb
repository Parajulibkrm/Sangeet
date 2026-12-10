cask "sangeet" do
  version "0.5.0"
  sha256 "e0db7659aaf4ecb8b22bcf7dd04b9f60f8140e6a39e7a3a3f59d46e2687e7a7e"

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
