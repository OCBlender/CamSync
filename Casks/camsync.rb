cask "camsync" do
  version "1.1.2"
  sha256 "f27714ce53673fc6e3dc0ec14ada50f5144f2e171f1bb4d800c155ceb4c2c396"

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
