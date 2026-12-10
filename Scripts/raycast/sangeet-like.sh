#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Like Current Track
# @raycast.mode silent
# @raycast.packageName Sangeet
# @raycast.icon 🎵
# @raycast.description Like or unlike the current track in Sangeet.

osascript -e 'tell application "Sangeet" to like track'
