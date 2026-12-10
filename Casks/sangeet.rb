cask "sangeet" do
  version "0.5.0"
  sha256 "9b6400dfcfe2048ff6ca089bb0f59ccb5754019595a76719fbeb32aa9c96d409"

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
