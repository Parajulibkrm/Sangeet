# Sangeet for Raycast
Script Commands that control Sangeet playback over AppleScript.
## Install
1. Open Raycast Settings → Extensions → Script Commands.
2. Click **+** (Add Directories) in the bottom-left corner.
3. Select this folder: `Scripts/raycast` in your Sangeet checkout.
4. Raycast indexes every executable `.sh` file here as a command.
## Commands
- **Play/Pause**, **Next Track**, **Previous Track** — playback control
- **Like Current Track** — like/unlike the current track
- **Now Playing** — inline `▶ Title — Artist` (or `Not Playing`)
- **Identify Song** — identify a song in the background without opening Sangeet
- **Identify & Play Song** — listen in the background and automatically play the matched song in Sangeet
- **Identify Mac Audio** — identify music playing on your Mac (works with headphones) and auto-play in Sangeet
- **Voice Search** — open Voice Search in Sangeet to search by speaking
- **Search Music** — search YouTube Music directly from Raycast (optional query argument)
- **Search YouTube** — search YouTube videos directly from Raycast (optional query argument)
Sangeet must be installed for the AppleScript commands to work.

Tip: pin Play/Pause and Now Playing as Raycast favourites or
favourite commands for one-key playback control.

Assign a Raycast Hotkey to **Identify Song** for instant one-key listening:
open Raycast Settings → Extensions → Sangeet → Identify Song and set a hotkey.
