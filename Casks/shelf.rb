cask "shelf" do
  version "1.2.0"
  sha256 "8d0190254fd9a68f8d9bb36c3688597dab88b9038e263b50d3db89194e04602b"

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
