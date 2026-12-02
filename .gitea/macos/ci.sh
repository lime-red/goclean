#!/bin/bash
# GoClean's macOS build, run inside a throwaway Tart VM (macOS 26 + Xcode 26.5) by the
# build Mac's job wrapper, from .gitea/workflows/macos.yml. cwd = the source.
#
# Xcode 26.0 / Swift 6.2 is the minimum; the guest macOS version doesn't matter.
set -euo pipefail
xcodebuild -version
swift --version

echo '== swift test'
swift test

echo '== universal release bundle (arm64 + x86_64)'
UNIVERSAL=1 APP_BUILD="${CI_SHORT:-1}" ./scripts/bundle_app.sh

# Re-sign with the fork's self-signed certificate (Gitea secret SIGNING_CERT_P12, a base64
# .p12 whose password is "goclean"; the secret itself is what's protected). macOS ties Full
# Disk Access to the signing certificate, so every build signed with it keeps the access
# granted to an earlier one; an ad-hoc build is a new app to TCC each time. Without the
# secret the build stays ad-hoc.
if [[ -n "${SIGNING_CERT_P12:-}" ]]; then
  echo '== signing with the GoClean Local Signing certificate'
  kc="$HOME/goclean-signing.keychain-db"
  kcpass=$(uuidgen)
  security delete-keychain "$kc" 2>/dev/null || true
  security create-keychain -p "$kcpass" "$kc"
  security set-keychain-settings "$kc"
  security unlock-keychain -p "$kcpass" "$kc"
  p12=$(mktemp -t signing).p12
  printf '%s' "$SIGNING_CERT_P12" | base64 -D > "$p12"
  security import "$p12" -k "$kc" -P goclean -T /usr/bin/codesign >/dev/null
  rm -f "$p12"
  security set-key-partition-list -S apple-tool:,apple: -s -k "$kcpass" "$kc" >/dev/null
  security list-keychains -d user -s "$kc" $(security list-keychains -d user | tr -d '"')
  # Sign by the certificate's SHA-1: the certificate isn't trusted here, so a name lookup
  # (which only finds valid identities) would miss it.
  identity=$(security find-certificate -c 'GoClean Local Signing' -Z "$kc" | awk '/SHA-1 hash:/ {print $3}')
  codesign --force --deep --keychain "$kc" --sign "$identity" build/GoClean.app
  codesign --verify --deep --strict --verbose=2 build/GoClean.app
  codesign -d -r- build/GoClean.app 2>&1 | grep designated
  security delete-keychain "$kc"
fi

# ditto keeps the bundle's symlinks, permissions and resource forks; a plain zip doesn't.
ditto -c -k --sequesterRsrc --keepParent build/GoClean.app "$CI_ARTIFACTS/GoClean.zip"
echo "== GoClean.zip: $(du -h "$CI_ARTIFACTS/GoClean.zip" | cut -f1)"

# Launch smoke test (advisory): catches a crash at launch. Full Disk Access can't be
# granted here, so the app runs without it.
echo '== launch smoke test'
open build/GoClean.app || true
sleep 10
if pgrep -x GoClean >/dev/null; then
  echo 'GoClean still running after 10 s'
  osascript -e 'quit app "GoClean"' 2>/dev/null || pkill -x GoClean || true
else
  echo '::warning::GoClean was not running 10 s after launch (crashed, or no GUI session in the VM)'
fi
