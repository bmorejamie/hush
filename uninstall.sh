#!/bin/zsh
# Stop hush and remove it. Leaves the log in ~/Library/Logs/hush.log.
PLIST=~/Library/LaunchAgents/dev.jjux.hush.plist
launchctl bootout gui/$(id -u) $PLIST 2>/dev/null || true
rm -f $PLIST ~/.local/bin/hush
echo "hush removed."
