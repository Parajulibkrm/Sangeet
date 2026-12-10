#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Next Track
# @raycast.mode silent
# @raycast.packageName Songeet
# @raycast.icon 🎵
# @raycast.description Skip to the next track in Songeet.

osascript -e 'tell application "Songeet" to next track'
