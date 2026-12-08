#!/bin/zsh
# Build hush, install it to ~/.local/bin, and start it at login.
# usage: ./install.sh [--trigger <bundle id prefix>]...   (default triggers are built in)
set -e
cd "$(dirname "$0")"
swiftc -O Sources/hush.swift -o hush
mkdir -p ~/.local/bin ~/Library/LaunchAgents ~/Library/Logs
cp hush ~/.local/bin/hush

PLIST=~/Library/LaunchAgents/dev.jjux.hush.plist
ARGS="    <string>$HOME/.local/bin/hush</string>
    <string>-v</string>"
for a in "$@"; do ARGS="$ARGS
    <string>$a</string>"; done

cat > $PLIST <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>dev.jjux.hush</string>
  <key>ProgramArguments</key>
  <array>
$ARGS
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/hush.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/hush.log</string>
</dict>
</plist>
PL

launchctl bootout gui/$(id -u) $PLIST 2>/dev/null || true
launchctl bootstrap gui/$(id -u) $PLIST
echo "hush is running. Log: ~/Library/Logs/hush.log"
