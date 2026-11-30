cask "camsync" do
  version "1.0.0"
  sha256 "b5006b40c3bdd6858e94e50d6e6793b1b3b5c88df80fcbbf35cce1b6d8e68a20"

  url "https://github.com/OCBlender/CamSync/releases/download/v#{version}/CamSync-#{version}.dmg"
  name "CamSync"
  desc "macOS menu bar audio recorder and waveform auto-aligner for camera clips"
  homepage "https://github.com/OCBlender/CamSync"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: ">= :sonoma"

  app "CamSync.app"

  zap trash: [
    "~/Library/Application Support/CamSync",
    "~/Library/Caches/io.github.camsync.app",
    "~/Library/Preferences/io.github.camsync.app.plist",
  ]

  caveats <<~EOS
    CamSync is currently distributed without Apple notarization.
    If macOS Gatekeeper reports that CamSync.app is damaged or from an
    unidentified developer, remove the quarantine attribute with:

      xattr -dr com.apple.quarantine /Applications/CamSync.app
  EOS
end
