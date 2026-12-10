#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Play/Pause
# @raycast.mode silent
# @raycast.packageName Sangeet
# @raycast.icon 🎵
# @raycast.description Toggle playback in Sangeet.

osascript -e 'tell application "Sangeet" to playpause'
