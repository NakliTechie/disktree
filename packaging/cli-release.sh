#!/usr/bin/env bash
# Build, sign and notarize a disktree-cli release (a cli-v* tag) on this Mac.
#
#   packaging/cli-release.sh 0.10.3
#
# The GUI's v* tags are built by .github/workflows/release.yml. disktree-cli uses cli-v*
# tags so that workflow never fires for it, and is built here because the Developer ID
# private key lives in this Mac's keychain; the signing and notary keys stay off GitHub
# (Chirag, 2026-11-29).
#
# Output in dist/cli-<version>/, the layout of cli-v0.10.1 and cli-v0.10.2:
#   disktree-cli_<version>_darwin_arm64.tar.gz   disktree-cli + LICENSE, no folder
#   disktree-cli_<version>_darwin_amd64.tar.gz
#   SHA256SUMS                                   over the two archives
# The binaries are signed before they are archived, so the checksums cover the signed
# bytes. A raw Mach-O cannot carry a stapled ticket, so Gatekeeper checks them online;
# they are signed and submitted because a signature is what that check reads. The
# submission id goes to dist/cli-<version>/notarize.env. Publish afterwards with
# `gh release create cli-v<version> --repo NakliTechie/disktree`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="${1:?usage: packaging/cli-release.sh X.Y.Z}"
IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Chirag Patnaik (ZLDMS5J4CF)}"
PROFILE="${NOTARY_PROFILE:-apple-personal-notary}"
WAIT="${NOTARY_WAIT:-60m}"

WORKSPACE_VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)"
[ "$WORKSPACE_VERSION" = "$VERSION" ] || {
	echo "release: Cargo.toml says $WORKSPACE_VERSION, not $VERSION" >&2; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "release: the tree has uncommitted changes" >&2; exit 1; }

TARGET_DIR="$(cargo metadata --format-version 1 --no-deps | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
OUT="dist/cli-$VERSION"
rm -rf "$OUT"
mkdir -p "$OUT"

for pair in aarch64-apple-darwin:darwin_arm64 x86_64-apple-darwin:darwin_amd64; do
	triple="${pair%%:*}"; platform="${pair#*:}"
	echo "==> $triple"
	cargo build --release --locked -p disktree-cli --target "$triple"
	stage="$OUT/$platform"
	mkdir -p "$stage"
	cp "$TARGET_DIR/$triple/release/disktree-cli" "$stage/disktree-cli"
	cp LICENSE "$stage/"
	codesign --force --timestamp --options runtime --sign "$IDENTITY" "$stage/disktree-cli"
	codesign --verify --strict --verbose=2 "$stage/disktree-cli"
	# No AppleDouble or extended-attribute entries in the archive.
	( cd "$stage" && COPYFILE_DISABLE=1 tar --no-mac-metadata -czf "../disktree-cli_${VERSION}_${platform}.tar.gz" disktree-cli LICENSE )
done
( cd "$OUT" && shasum -a 256 disktree-cli_*.tar.gz > SHA256SUMS && cat SHA256SUMS )

ZIP="$OUT/disktree-cli-$VERSION-notarize.zip"
( cd "$OUT" && ditto -c -k --keepParent darwin_arm64/disktree-cli "$(basename "$ZIP")" \
	&& zip -qg "$(basename "$ZIP")" darwin_amd64/disktree-cli )

LOG="$OUT/notarize.log"
set +e
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait --timeout "$WAIT" 2>&1 | tee "$LOG"
CODE=${PIPESTATUS[0]}
set -e
ID="$(awk '/^ *id: /{print $2; exit}' "$LOG")"
STATUS="$(awk -F': ' '/^ *status: /{s=$2} END{print s}' "$LOG")"
[ -n "$ID" ] || { echo "release: Apple returned no submission id; read $LOG" >&2; exit 1; }

# Quoted, because the identity carries the team id in parentheses.
cat > "$OUT/notarize.env" <<REC
VERSION='$VERSION'
SUBMISSION_ID='$ID'
STATUS='$STATUS'
IDENTITY='$IDENTITY'
REC
rm -f "$ZIP"

if [ "$CODE" -ne 0 ] || [ "$STATUS" != Accepted ]; then
	echo "release: submission $ID is '$STATUS' (notarytool exit $CODE); publish only after Apple accepts it" >&2
	exit 1
fi
echo "release: disktree-cli $VERSION signed and notarized (submission $ID); publish $OUT with gh release create cli-v$VERSION"
