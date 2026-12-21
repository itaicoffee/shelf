cask "shelf" do
  version "1.2.1"
  sha256 "4754a89718bfe545250c8c6a5653bc8477ae40fb0677fca0c3fb17d5707f0afe"

  url "https://github.com/itaicoffee/shelf/releases/download/v#{version}/Shelf-#{version}.zip"
  name "Shelf"
  desc "Tiny calibre-style e-book library with automatic Kindle sync"
  homepage "https://github.com/itaicoffee/shelf"

  depends_on macos: ">= :sonoma"

  app "Shelf.app"

  # The app is ad-hoc signed (not notarized); clear the download quarantine so it opens normally.
  postflight do
    system_command "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "#{appdir}/Shelf.app"]
  end

  uninstall quit: "io.github.itaicoffee.shelf"

  zap trash: [
    "~/Library/Caches/Shelf",
    "~/Library/Preferences/io.github.itaicoffee.shelf.plist",
  ]
end
