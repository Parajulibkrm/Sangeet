#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Search YouTube
# @raycast.mode silent
# @raycast.packageName Sangeet
# @raycast.icon 📺
# @raycast.argument1 { "type": "text", "placeholder": "Video or channel", "optional": true, "percentEncoded": true }
# @raycast.description Search YouTube videos in Sangeet.

if [ -n "$1" ]; then
  open "sangeet://search-youtube?q=$1"
else
  open "sangeet://search-youtube"
fi
