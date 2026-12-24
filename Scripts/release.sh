#!/bin/zsh
# Ships a Sidestep update: builds main, signs the zip for Sparkle, writes the appcast and
# publishes a release on this repo. Installed copies pick it up through SUFeedURL.
# The EdDSA key is read from the login keychain by sign_update.
#
#   Scripts/release.sh [version] [--notes "text"] [--dry-run]
#
# version defaults to the latest release's patch + 1 (1.0.0 for the first). Build number is
# the commit count. --dry-run builds and signs into build/release and publishes nothing.
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

REPO="alirezamohammadpoor/sidestep"
NAME="Sidestep"
MIN_OS="14.0"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/release"
VERSION=""; NOTES=""; DRY=0
while (( $# )); do
  case "$1" in
    --notes) NOTES="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) VERSION="$1"; shift ;;
  esac
done

cd "$ROOT"
if (( ! DRY )); then
  git fetch -q origin main
  [[ -z "$(git status --porcelain --untracked-files=no)" && "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] \
    || { echo "Commit and push first: the release must be origin/main."; exit 1; }
fi

if [[ -z "$VERSION" ]]; then
  LAST=$(gh release view --repo "$REPO" --json tagName -q .tagName 2>/dev/null | sed 's/^v//' || true)
  if [[ -z "$LAST" ]]; then VERSION="1.0.0"
  else IFS=. read -r MA MI PA <<< "$LAST"; VERSION="$MA.$MI.$((PA + 1))"; fi
fi
BUILD=$(git rev-list --count HEAD)
COMMIT=$(git rev-parse --short HEAD)
[[ -n "$NOTES" ]] || NOTES=$(git log -1 --pretty=%s)
echo "$NAME $VERSION ($BUILD) from $COMMIT"

VERSION="$VERSION" BUILD="$BUILD" ./build.sh
APP="$ROOT/build/$NAME.app"
"$APP/Contents/MacOS/$NAME" --self-test | tail -1 | grep -q "passed" || { echo "Self-test failed."; exit 1; }
[[ "$(/usr/libexec/PlistBuddy -c 'Print SUFeedURL' "$APP/Contents/Info.plist")" == *"$REPO"* ]] \
  || { echo "The build's SUFeedURL doesn't point at $REPO."; exit 1; }

rm -rf "$OUT" && mkdir -p "$OUT"
ZIP="$NAME-$VERSION.zip"
ditto -c -k --keepParent "$APP" "$OUT/$ZIP"
SIG=$("$ROOT/vendor/sign_update" "$OUT/$ZIP")   # sparkle:edSignature="…" length="…"
URL="https://github.com/$REPO/releases/download/v$VERSION/$ZIP"

cat > "$OUT/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>$NAME</title>
    <item>
      <title>$NAME $VERSION</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>
      <description><![CDATA[$NOTES ($COMMIT)]]></description>
      <enclosure url="$URL" type="application/octet-stream" $SIG />
    </item>
  </channel>
</rss>
XML
grep -q 'sparkle:edSignature' "$OUT/appcast.xml" || { echo "Signing failed: no edSignature."; exit 1; }

if (( DRY )); then
  echo "Dry run: $OUT/$ZIP and $OUT/appcast.xml"
  exit 0
fi
gh release create "v$VERSION" "$OUT/$ZIP" "$OUT/appcast.xml" --repo "$REPO" \
  --title "$NAME $VERSION" --notes "$NOTES (build $BUILD, $COMMIT)"
echo "Published v$VERSION"
