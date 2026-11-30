cask "camsync" do
  version "1.0.3"
  sha256 "778d4526482f8c8f3265e6f245c1c08c3cfae6e99067b0104d6ffcdfbf0a4595"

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
