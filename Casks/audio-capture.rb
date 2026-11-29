cask "audio-capture" do
  version "0.5.0"
  sha256 :no_check

  url "https://github.com/Mieraidihaimu/audio-capture/releases/download/v#{version}/AudioCapture-#{version}.dmg"
  name "Audio Capture"
  desc "Native macOS menu bar audio recorder with local WhisperKit transcription"
  homepage "https://github.com/Mieraidihaimu/audio-capture"

  depends_on macos: ">= :tahoe"

  app "Audio Capture.app"

  zap trash: [
    "~/Library/Application Support/Audio Capture",
    "~/Library/Preferences/local.poc.AudioCapture.plist",
  ]
end
