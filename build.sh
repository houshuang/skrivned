#!/bin/bash
set -e
swift build -c release
cp .build/release/skrivned ~/.local/bin/
codesign -s "Skrivned Dev" -i com.skrivned.agent --force ~/.local/bin/skrivned
echo "Installed and signed ~/.local/bin/skrivned"

# A plain kickstart keeps launchd's launch constraint from the previous binary,
# so the re-signed one is refused with OS_REASON_CODESIGNING. Re-registering
# the agent records the new signature.
PLIST=~/Library/LaunchAgents/com.skrivned.agent.plist
if [ -f "$PLIST" ]; then
    launchctl bootout "gui/$(id -u)/com.skrivned.agent" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$PLIST"
    echo "Restarted com.skrivned.agent"
fi
