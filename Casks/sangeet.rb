cask "sangeet" do
  version "0.5.2"
  sha256 "0ab51a2228895c05cc73ebc1fc128a17a10717c6d1e1ad8d3986163acac8f8df"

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
