#!/usr/bin/env bash
set -euo pipefail
# TheOrcDev fork: build OpenUsage 0.7.0 as the real app (bundle id com.robinebers.openusage, so it
# reuses the existing settings) and install it to /Applications. No SUFeedURL is written and the
# updater is hard-disabled in UpdaterController, so it can never auto-update to upstream 0.8.x.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
sed -e 's/^BUNDLE_ID=.*/BUNDLE_ID="com.robinebers.openusage"/' \
    -e 's/\$APP_VERSION-dev/$APP_VERSION/' \
    script/build_and_run.sh > script/.build_fork.tmp.sh
chmod +x script/.build_fork.tmp.sh
script/.build_fork.tmp.sh build
rm -f script/.build_fork.tmp.sh
pkill -x OpenUsage >/dev/null 2>&1 || true
rm -rf /Applications/OpenUsage.app
cp -R dist/OpenUsage.app /Applications/OpenUsage.app
/usr/bin/open /Applications/OpenUsage.app
echo "==> installed /Applications/OpenUsage.app ($(defaults read /Applications/OpenUsage.app/Contents/Info.plist CFBundleShortVersionString))"
