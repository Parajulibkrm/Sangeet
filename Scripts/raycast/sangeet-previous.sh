#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Previous Track
# @raycast.mode silent
# @raycast.packageName Sangeet
# @raycast.icon 🎵
# @raycast.description Go to the previous track in Sangeet.

osascript -e 'tell application "Sangeet" to previous track'
