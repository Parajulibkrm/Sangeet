#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Previous Track
# @raycast.mode silent
# @raycast.packageName Songeet
# @raycast.icon 🎵
# @raycast.description Go to the previous track in Songeet.

osascript -e 'tell application "Songeet" to previous track'
