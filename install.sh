#!/usr/bin/env bash
# install.sh — build Awake, install it to /Applications, ensure the passwordless
# pmset grant is present, and launch it.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="Awake"
APP="/Applications/$APP_NAME.app"
USER_NAME="$(id -un)"

echo "Awake installer"
echo "==============="
echo "This will:"
echo "  1. Build $APP_NAME.app into /Applications."
echo "  2. Install the passwordless pmset disablesleep grant (if not already present)."
echo "  3. Launch $APP_NAME."
echo ""
if [ "${1:-}" != "--yes" ] && [ "${1:-}" != "-y" ]; then
  read -r -p "Continue? [y/N] " reply
  case "$reply" in [yY]*) ;; *) echo "Aborted."; exit 1 ;; esac
fi

"$REPO/build.sh" /Applications

if ! sudo -n /usr/bin/pmset -a disablesleep 0 2>/dev/null; then
  echo "==> Installing passwordless grant"
  "$REPO/grant.sh" --yes
fi

open "$APP"
echo "Installed and launched $APP."
