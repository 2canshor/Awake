#!/usr/bin/env bash
# uninstall.sh — completely remove Awake: restore normal sleep, remove the app,
# the login item, AND the passwordless grant.
set -uo pipefail

APP_NAME="Awake"
APP="/Applications/$APP_NAME.app"
BUNDLE_ID="local.carson.Awake"
SUDOERS_DST="/etc/sudoers.d/awake-disablesleep"
LEGACY_SUDOERS="/etc/sudoers.d/sleepless-disablesleep"
LAUNCH_AGENT="$HOME/Library/LaunchAgents/$BUNDLE_ID.plist"

echo "Awake uninstaller"
echo "================="

echo "==> Restoring normal sleep (disablesleep 0)"
sudo -n /usr/bin/pmset -a disablesleep 0 2>/dev/null || sudo /usr/bin/pmset -a disablesleep 0 || true

echo "==> Quitting app + removing login item"
osascript -e "quit app \"$APP_NAME\"" 2>/dev/null || true
pkill -x "$APP_NAME" 2>/dev/null || true
launchctl bootout "gui/$(id -u)/$BUNDLE_ID" 2>/dev/null || true
rm -f "$LAUNCH_AGENT"

echo "==> Removing $APP"
rm -rf "$APP"

echo "==> Removing passwordless grant"
sudo rm -f "$SUDOERS_DST" "$LEGACY_SUDOERS"
sudo visudo -c >/dev/null && echo "    sudoers parses cleanly"

echo "==> Verifying the grant is gone"
sudo -k
if sudo -n /usr/bin/pmset -a disablesleep 0 2>/dev/null; then
  echo "    warning: pmset still ran without a password — check /etc/sudoers.d"
else
  echo "    revoked: 'sudo -n pmset' now requires a password again."
fi

echo ""
echo "Done. Awake and its grant are removed."
echo "Clear preferences with: defaults delete $BUNDLE_ID 2>/dev/null || true"
