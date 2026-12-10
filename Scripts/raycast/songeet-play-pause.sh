#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Play/Pause
# @raycast.mode silent
# @raycast.packageName Songeet
# @raycast.icon 🎵
# @raycast.description Toggle playback in Songeet.

osascript -e 'tell application "Songeet" to playpause'
