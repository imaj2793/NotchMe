cask "notchme" do
  version "0.1.7"
  sha256 "3ed76901618aba2c13fe978d101d21c9aa502eaa1e222bc3baf3aff4423227e7"

  url "https://github.com/imaj2793/NotchMe/releases/download/v#{version}/NotchMe-v#{version}.dmg"
  name "NotchMe"
  desc "macOS notch companion"
  homepage "https://github.com/imaj2793/NotchMe"

  depends_on macos: :ventura

  app "NotchMe.app"
end
