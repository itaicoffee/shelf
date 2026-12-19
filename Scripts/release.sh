#!/bin/zsh
# Cuts a GitHub release and points the Homebrew cask at it.
# Usage: Scripts/release.sh 1.0.1   (bumps VERSION, builds, uploads, updates Casks/shelf.rb, commits, pushes)
set -euo pipefail
cd "$(dirname "$0")/.."
NEW="${1:-$(cat VERSION)}"
echo "$NEW" > VERSION
./build.sh
ZIP="build/Shelf-$NEW.zip"
rm -f "$ZIP" && ditto -c -k --keepParent build/Shelf.app "$ZIP"
SHA=$(shasum -a 256 "$ZIP" | awk '{print $1}')
sed -i '' -E "s/^  version \".*\"/  version \"$NEW\"/; s/^  sha256 \".*\"/  sha256 \"$SHA\"/" Casks/shelf.rb
git add VERSION Casks/shelf.rb
git commit -m "Release $NEW" || true
git tag -f "v$NEW"
git push origin HEAD --tags
gh release create "v$NEW" "$ZIP" --title "Shelf $NEW" --notes "brew tap itaicoffee/shelf https://github.com/itaicoffee/shelf && brew install --cask shelf" 2>/dev/null \
  || gh release upload "v$NEW" "$ZIP" --clobber
echo "Released $NEW ($SHA)"
