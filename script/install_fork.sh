#!/usr/bin/env bash
set -euo pipefail
# TheOrcDev fork: build OrcUsage (OpenUsage 0.7.0 fork) as com.orcdev.orcusage and install it to
# /Applications/OrcUsage.app. Copies settings and Application Support from a previous OpenUsage
# install, then removes OpenUsage.app. No SUFeedURL is written and the updater is hard-disabled in
# UpdaterController, so it can never auto-update to upstream 0.8.x.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

OLD_BUNDLE_ID="com.robinebers.openusage"
NEW_BUNDLE_ID="com.orcdev.orcusage"
OLD_APP="/Applications/OpenUsage.app"
NEW_APP="/Applications/OrcUsage.app"

sed -e "s/^BUNDLE_ID=.*/BUNDLE_ID=\"$NEW_BUNDLE_ID\"/" \
    -e 's/\$APP_VERSION-dev/$APP_VERSION/' \
    script/build_and_run.sh > script/.build_fork.tmp.sh
chmod +x script/.build_fork.tmp.sh
script/.build_fork.tmp.sh build
rm -f script/.build_fork.tmp.sh

# Detect a leftover OpenUsage login item (SMAppService / classic login items) before we remove the app.
HAD_LOGIN=0
if perl -e 'alarm 5; exec @ARGV' sfltool dumpbtm 2>/dev/null | grep -qi -e "$OLD_BUNDLE_ID" -e "$OLD_APP" -e "OpenUsage.app"; then
  HAD_LOGIN=1
fi
if osascript -e 'tell application "System Events" to get the name of every login item' 2>/dev/null | grep -q "OpenUsage"; then
  HAD_LOGIN=1
fi

# Migrate UserDefaults if OrcUsage has no layout yet and OpenUsage still has one.
if ! defaults read "$NEW_BUNDLE_ID" openusage.layout.v2 >/dev/null 2>&1; then
  if defaults read "$OLD_BUNDLE_ID" openusage.layout.v2 >/dev/null 2>&1; then
    TMP_PLIST="$(mktemp /tmp/orcusage-defaults.XXXXXX.plist)"
    defaults export "$OLD_BUNDLE_ID" "$TMP_PLIST"
    defaults import "$NEW_BUNDLE_ID" "$TMP_PLIST"
    rm -f "$TMP_PLIST"
    echo "==> migrated settings from $OLD_BUNDLE_ID"
  fi
fi
if [ "$HAD_LOGIN" -eq 1 ]; then
  defaults write "$NEW_BUNDLE_ID" fork.migrateLaunchAtLogin -bool true
  echo "==> will register OrcUsage as a login item on first launch"
fi

# Copy Application Support (auth cache, etc.) if the destination isn't already there.
OLD_SUPPORT="$HOME/Library/Application Support/OpenUsage"
NEW_SUPPORT="$HOME/Library/Application Support/OrcUsage"
if [ -d "$OLD_SUPPORT" ] && [ ! -d "$NEW_SUPPORT" ]; then
  cp -R "$OLD_SUPPORT" "$NEW_SUPPORT"
  echo "==> copied Application Support data"
fi

pkill -x OrcUsage >/dev/null 2>&1 || true
pkill -x OpenUsage >/dev/null 2>&1 || true
sleep 1

# Drop classic login items named OpenUsage; SMAppService is re-registered by the new app on launch.
osascript -e 'tell application "System Events" to delete (every login item whose name is "OpenUsage")' >/dev/null 2>&1 || true

rm -rf "$OLD_APP" "$NEW_APP"
# The staged bundle is dist/OrcUsage.app (APP_DISPLAY).
if [ ! -d "$ROOT_DIR/dist/OrcUsage.app" ]; then
  echo "missing dist/OrcUsage.app" >&2
  exit 1
fi
cp -R "$ROOT_DIR/dist/OrcUsage.app" "$NEW_APP"

if [ "$HAD_LOGIN" -eq 1 ]; then
  osascript -e "tell application \"System Events\" to make login item at end with properties {path:\"$NEW_APP\", hidden:false}" >/dev/null 2>&1 || true
fi


# Install the Ogre usage sync (read-only rsync of session JSONL every 15 minutes).
mkdir -p "$HOME/bin" "$HOME/Library/Logs/OrcUsage" "$HOME/Library/Application Support/OrcUsage/ogre-mirror"
install -m 755 "$ROOT_DIR/script/sync_ogre_usage.sh" "$HOME/bin/sync-ogre-usage.sh"
# Keep the older launchd program path working.
cat > "$HOME/bin/sync-ogre-codex.sh" << 'WRAP'
#!/bin/bash
exec "$HOME/bin/sync-ogre-usage.sh" "$@"
WRAP
chmod +x "$HOME/bin/sync-ogre-codex.sh"
PLIST="$HOME/Library/LaunchAgents/local.sync-ogre-codex.plist"
cat > "$PLIST" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.sync-ogre-codex</string>
  <key>ProgramArguments</key><array>
    <string>$HOME/bin/sync-ogre-usage.sh</string>
  </array>
  <key>StartInterval</key><integer>900</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/OrcUsage/ogre-sync.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/OrcUsage/ogre-sync.log</string>
</dict></plist>
PLIST
launchctl bootout "gui/$(id -u)/local.sync-ogre-codex" >/dev/null 2>&1 || true
launchctl bootstrap "gui/$(id -u)" "$PLIST" >/dev/null 2>&1 || launchctl load "$PLIST" >/dev/null 2>&1 || true
echo "==> Ogre usage sync installed (every 15 min, $HOME/Library/Application Support/OrcUsage/ogre-mirror)"

/usr/bin/open "$NEW_APP"
echo "==> installed $NEW_APP ($(defaults read "$NEW_APP/Contents/Info.plist" CFBundleShortVersionString))"
echo "==> bundle id $(defaults read "$NEW_APP/Contents/Info.plist" CFBundleIdentifier)"
