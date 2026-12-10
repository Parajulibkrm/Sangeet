#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Now Playing
# @raycast.mode inline
# @raycast.packageName Songeet
# @raycast.icon 🎵
# @raycast.description Show the current Songeet track and playback state.

info=$(osascript -e 'tell application "Songeet" to get player info' 2>/dev/null)

printf '%s' "$info" | /usr/bin/python3 -c '
import json
import sys

try:
    data = json.loads(sys.stdin.read() or "{}")
except Exception:
    print("Not Playing")
    raise SystemExit

if not isinstance(data, dict):
    print("Not Playing")
    raise SystemExit

track = data.get("currentTrack") or {}
if not isinstance(track, dict):
    print("Not Playing")
    raise SystemExit

title = str(track.get("name") or "").strip()
artist = str(track.get("artist") or "").strip()
if not title:
    print("Not Playing")
    raise SystemExit

icon = "▶" if data.get("isPlaying") else "⏸"
label = f"{title} — {artist}" if artist else title
print(f"{icon} {label}")
'
