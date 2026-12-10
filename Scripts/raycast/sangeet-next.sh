#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Next Track
# @raycast.mode silent
# @raycast.packageName Sangeet
# @raycast.icon 🎵
# @raycast.description Skip to the next track in Sangeet.

osascript -e 'tell application "Sangeet" to next track'
