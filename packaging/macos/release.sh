#!/usr/bin/env bash
# Build, sign and notarize a Ferrule release on this Mac.
#
#   release.sh submit   build every target, sign the macOS ones, send them to Apple, wait
#   release.sh finish   staple and re-zip once Apple has accepted, then checksum everything
#
# Signing happens here rather than in CI because the Developer ID private key lives in this
# Mac's keychain. CI still runs `make check` against the tag, so the gate is unchanged.
#
# `submit` records what it sent (version, the app's code hash, the identity, the submission
# id) in dist/notarize.env. `finish` refuses an app or a version that no longer matches that
# record, and refuses a submission Apple has not accepted, so a later build can never be
# stapled and published under a name Apple never saw.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

VERSION="${FERRULE_VERSION:?set FERRULE_VERSION, e.g. v1.3.0}"
IDENTITY="${FERRULE_SIGN_IDENTITY:?set FERRULE_SIGN_IDENTITY}"
PROFILE="${FERRULE_NOTARY_PROFILE:-apple-personal-notary}"
WAIT="${FERRULE_NOTARY_WAIT:-30m}"

APP="dist/Ferrule.app"
APP_ZIP="dist/Ferrule-macos.zip"
SUBMIT_ZIP="dist/ferrule-${VERSION}-notarize.zip"
RECORD="dist/notarize.env"

# The app's code hash, which the notarization ticket is bound to. One hex value or nothing.
cdhash() {
	local hash
	hash="$(codesign -dv --verbose=4 "$APP" 2>&1 | awk -F= '/^CDHash=/{print $2}')"
	[[ "$hash" =~ ^[0-9a-f]{40,64}$ ]] || { echo "release: could not read the code hash of $APP" >&2; return 1; }
	printf '%s\n' "$hash"
}

notary_status() {
	local out
	if ! out="$(xcrun notarytool info "$1" --keychain-profile "$PROFILE" 2>&1)"; then
		echo "release: could not read submission $1 from Apple: $out" >&2
		return 1
	fi
	awk -F': ' '/^ *status:/{print $2; exit}' <<<"$out"
}

submit() {
	# Forget any earlier submission first, so a failed build cannot leave an old app finishable.
	rm -f "$RECORD"

	echo "release: building every target at $VERSION"
	make --no-print-directory dist VERSION="$VERSION" SIGN_IDENTITY="$IDENTITY"
	make --no-print-directory app-dist VERSION="$VERSION" SIGN_IDENTITY="$IDENTITY"

	# app-dist zips and removes the bundle; unpack it again, because notarization needs the
	# bundle and `finish` staples the bundle rather than the zip.
	#
	# ditto, not unzip: unzip turns the archive's metadata into ._AppleDouble files inside
	# the bundle, and every one of them is a resource the signature did not seal, so
	# Gatekeeper refuses the app with "a sealed resource is missing or invalid" after a
	# staple that otherwise succeeded.
	rm -rf "$APP"
	( cd dist && ditto -x -k "$(basename "$APP_ZIP")" . )

	HASH="$(cdhash)" || exit 1

	# One submission for everything signed: the app bundle and both macOS command-line
	# binaries. Apple issues a ticket per signed item. Only the bundle can be stapled; the
	# binaries rely on the online check, which is why they are signed and submitted at all.
	rm -f "$SUBMIT_ZIP"
	( cd dist && ditto -c -k --keepParent Ferrule.app "$(basename "$SUBMIT_ZIP")" )
	( cd dist && zip -qg "$(basename "$SUBMIT_ZIP")" ferrule-darwin-arm64 ferrule-darwin-amd64 )

	echo "release: submitting to Apple (up to $WAIT)"
	LOG="dist/notarize.log"
	set +e
	xcrun notarytool submit "$SUBMIT_ZIP" --keychain-profile "$PROFILE" --wait --timeout "$WAIT" 2>&1 | tee "$LOG"
	STATUS_CODE=${PIPESTATUS[0]}
	set -e
	ID="$(awk '/^ *id: /{print $2; exit}' "$LOG")"
	[ -n "$ID" ] || { echo "release: Apple returned no submission id; read $LOG" >&2; exit 1; }

	# Quoted, because the identity carries the team id in parentheses and `finish` reads this
	# file with `.` — unquoted, the shell tries to run a subshell and the finish step dies
	# after Apple has already accepted the build.
	cat > "$RECORD" <<EOF
SUBMITTED_VERSION='$VERSION'
SUBMITTED_CDHASH='$HASH'
SUBMITTED_IDENTITY='$IDENTITY'
SUBMISSION_ID='$ID'
EOF
	echo "release: recorded submission $ID in $RECORD"

	if [ "$STATUS_CODE" -ne 0 ]; then
		echo "release: notarytool exited $STATUS_CODE. If it is still in progress, run 'finish' later;" >&2
		echo "         otherwise read: xcrun notarytool log $ID --keychain-profile $PROFILE" >&2
		exit "$STATUS_CODE"
	fi
}

finish() {
	[ -f "$RECORD" ] || { echo "release: no $RECORD; run submit first" >&2; exit 1; }
	# shellcheck source=/dev/null
	. "$RECORD"
	for field in SUBMITTED_VERSION SUBMITTED_CDHASH SUBMITTED_IDENTITY SUBMISSION_ID; do
		[ -n "${!field:-}" ] || { echo "release: $RECORD has no $field; run submit again" >&2; exit 1; }
	done
	[ "$VERSION" = "$SUBMITTED_VERSION" ] || {
		echo "release: asked for $VERSION but $SUBMITTED_VERSION was submitted; run submit again" >&2; exit 1; }
	[ "$IDENTITY" = "$SUBMITTED_IDENTITY" ] || {
		echo "release: the app was signed as '$SUBMITTED_IDENTITY', not '$IDENTITY'; run submit again" >&2; exit 1; }
	test -d "$APP" || { echo "release: $APP is missing; run submit again" >&2; exit 1; }
	CURRENT="$(cdhash)" || exit 1
	[ "$CURRENT" = "$SUBMITTED_CDHASH" ] || {
		echo "release: $APP is not the app that was submitted (code hash changed); run submit again" >&2; exit 1; }

	STATUS="$(notary_status "$SUBMISSION_ID")" || exit 1
	case "$STATUS" in
		Accepted) ;;
		"In Progress")
			echo "release: Apple is still checking submission $SUBMISSION_ID; run finish later" >&2; exit 1 ;;
		*)
			echo "release: Apple marked submission $SUBMISSION_ID '${STATUS:-unknown}'." >&2
			echo "         Read: xcrun notarytool log $SUBMISSION_ID --keychain-profile $PROFILE" >&2; exit 1 ;;
	esac

	xcrun stapler staple "$APP"
	xcrun stapler validate "$APP"
	spctl --assess --type execute --verbose=2 "$APP"

	# Re-zip from the stapled bundle, so the download carries its own ticket and opens on a
	# Mac that is offline or behind a filter.
	rm -f "$APP_ZIP"
	( cd dist && ditto -c -k --keepParent Ferrule.app "$(basename "$APP_ZIP")" )
	rm -rf "$APP" "$SUBMIT_ZIP" "$RECORD" dist/notarize.log

	# The installer ships with the tag and is covered by the same checksums as the binaries
	# it fetches, exactly as the old CI job did it.
	cp install.sh dist/
	( cd dist && rm -f SHA256SUMS && shasum -a 256 ferrule-* Ferrule-macos.zip install.sh > SHA256SUMS && cat SHA256SUMS )

	echo
	echo "release: $VERSION is signed, notarized and stapled (submission $SUBMISSION_ID)"
	ls -1 dist
}

case "${1:-}" in
	submit) submit ;;
	finish) finish ;;
	*) echo "usage: release.sh submit|finish" >&2; exit 2 ;;
esac
