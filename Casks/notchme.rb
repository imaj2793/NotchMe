cask "notchme" do
  version "0.1.6"
  sha256 "6353e39210bbaf447e0f6d1a3a4d781ec26ce490e5608963dcc965fbcf478349"

  url "https://github.com/imaj2793/NotchMe/releases/download/v#{version}/NotchMe-v#{version}.dmg"
  name "NotchMe"
  desc "macOS notch companion"
  homepage "https://github.com/imaj2793/NotchMe"

  depends_on macos: :ventura

  app "NotchMe.app"
end
