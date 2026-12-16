cask "sangeet" do
  version "0.6.0"
  sha256 "42215e889aafff581b3d2d617c9cd055ef3d76481bb8c96831e929eb9a87a206"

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
