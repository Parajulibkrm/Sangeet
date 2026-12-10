#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Like Current Track
# @raycast.mode silent
# @raycast.packageName Songeet
# @raycast.icon 🎵
# @raycast.description Like or unlike the current track in Songeet.

osascript -e 'tell application "Songeet" to like track'
