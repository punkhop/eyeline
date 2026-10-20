#!/bin/bash
cd ~/dev/personal/eyeline && ./build.sh > /tmp/eyeline-build.log 2>&1
open /Applications/Eyeline.app
