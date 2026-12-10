#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Search Music
# @raycast.mode silent
# @raycast.packageName Sangeet
# @raycast.icon 🔍
# @raycast.argument1 { "type": "text", "placeholder": "Song, artist, or album", "optional": true, "percentEncoded": true }
# @raycast.description Search YouTube Music in Sangeet.

if [ -n "$1" ]; then
  open "sangeet://search?q=$1"
else
  open "sangeet://search"
fi
