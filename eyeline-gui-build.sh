#!/bin/bash
# Run by the build launch agent in the logged-in session (codesign needs the keychain).
cd ~/dev/personal/eyeline && ./build.sh > /tmp/eyeline-build.log 2>&1
# Restart the launch-agent copy on the new build; before the agent is registered, just open it.
launchctl kickstart -k "gui/$(id -u)/net.g27.eyeline.agent" 2>/dev/null || open /Applications/Eyeline.app
