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
    SERVICE="gui/$(id -u)/com.skrivned.agent"
    launchctl bootout "$SERVICE" 2>/dev/null || true
    # bootout returns before the service is torn down; bootstrapping too early
    # fails with "Bootstrap failed: 5: Input/output error".
    for _ in $(seq 50); do
        launchctl print "$SERVICE" >/dev/null 2>&1 || break
        sleep 0.1
    done
    for attempt in 1 2 3; do
        launchctl bootstrap "gui/$(id -u)" "$PLIST" && break
        [ "$attempt" = 3 ] && exit 1
        sleep 1
    done
    echo "Restarted com.skrivned.agent"
fi
