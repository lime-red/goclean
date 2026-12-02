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

# Sign with the repo's own certificate (secret SIGNING_CERT_P12), via the shared runner's
# bin/sign-app, so Full Disk Access granted to one build carries over to the next. Without
# the secret the build stays ad hoc.
bash "$CI_SIGN_APP" build/GoClean.app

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
