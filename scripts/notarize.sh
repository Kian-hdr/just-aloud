#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT/scripts/version.sh"
VERSION="${VERSION:-$JUST_ALOUD_RELEASE_VERSION}"
PROFILE="${NOTARY_PROFILE:-}"
APP="${APP_PATH:-$ROOT/build/Just Aloud.app}"
ARCHIVE="${ARCHIVE_PATH:-$ROOT/artifacts/Just-Aloud-$VERSION.zip}"
[ -n "$PROFILE" ] || {
    printf 'NOTARY_PROFILE must name an existing notarytool Keychain profile.\n' >&2
    printf 'This script never accepts raw Apple credentials.\n' >&2
    exit 2
}
[ -f "$ARCHIVE" ] || { printf 'Missing archive: %s\n' "$ARCHIVE" >&2; exit 1; }

RESULT="$(dirname "$ARCHIVE")/notary-app.json"
LOG="$(dirname "$ARCHIVE")/notary-app-log.json"
xcrun notarytool submit "$ARCHIVE" --keychain-profile "$PROFILE" --wait --output-format json > "$RESULT"
test "$(plutil -extract status raw "$RESULT")" = Accepted
xcrun notarytool log "$(plutil -extract id raw "$RESULT")" --keychain-profile "$PROFILE" "$LOG"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
spctl --assess --type execute --verbose=2 "$APP"
rm -f "$ARCHIVE" "$ARCHIVE.sha256"
ditto -c -k --norsrc --noextattr --noqtn --noacl --keepParent "$APP" "$ARCHIVE"
(cd "$(dirname "$ARCHIVE")" && shasum -a 256 "$(basename "$ARCHIVE")") > "$ARCHIVE.sha256"
printf 'Notarized and stapled %s\n' "$APP"
