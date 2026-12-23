#!/bin/bash
# Generate a signed Sparkle feed for the exact stapled ZIP. Publish after its release asset is live.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT/scripts/version.sh"
VERSION="${VERSION:-$JUST_ALOUD_RELEASE_VERSION}"
BUILD_NUMBER="${BUILD_NUMBER:-$JUST_ALOUD_RELEASE_BUILD}"
ARCHIVE="${1:?Pass the stapled app ZIP}"
FEED="${2:?Pass output appcast.xml path}"
URL="${3:-https://github.com/Kian-hdr/just-aloud/releases/download/just-aloud-v$VERSION/Just-Aloud-$VERSION.zip}"
SIGN_UPDATE="${SPARKLE_SIGN_UPDATE:?Pass the pinned Sparkle sign_update tool path}"
ACCOUNT="just-aloud"
SIGNATURE=$("$SIGN_UPDATE" --account "$ACCOUNT" -p "$ARCHIVE")
python3 - "$ARCHIVE" "$FEED" "$URL" "$VERSION" "$BUILD_NUMBER" "$SIGNATURE" "$ROOT/Documentation/RELEASE-$VERSION.md" <<'PY'
import sys
from pathlib import Path
from email.utils import formatdate
from xml.sax.saxutils import escape, quoteattr
archive, feed, url, version, build, signature, notes = sys.argv[1:]
notes = Path(notes).read_text().replace(']]>', ']]]]><![CDATA[>')
Path(feed).write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <title>Just Aloud</title>
    <sparkle:bundleIdentifier>space.exlumina.justaloud</sparkle:bundleIdentifier>
    <item>
      <title>{escape(version)}</title>
      <pubDate>{formatdate(usegmt=True)}</pubDate>
      <sparkle:version>{escape(build)}</sparkle:version>
      <sparkle:shortVersionString>{escape(version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
      <description sparkle:format="markdown"><![CDATA[{notes}]]></description>
      <enclosure url={quoteattr(url)} length="{Path(archive).stat().st_size}" type="application/octet-stream" sparkle:edSignature={quoteattr(signature)}/>
    </item>
  </channel>
</rss>''')
PY
"$SIGN_UPDATE" --account "$ACCOUNT" "$FEED"
"$SIGN_UPDATE" --account "$ACCOUNT" --verify "$FEED"
"$SIGN_UPDATE" --account "$ACCOUNT" --verify "$ARCHIVE" "$SIGNATURE"
