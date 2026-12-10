import { showHUD } from "@raycast/api";
import { getPlayerInfo, runAppleScript } from "./sangeet";

export default async function PlayPause() {
  try {
    await runAppleScript("playpause");
    const info = await getPlayerInfo();
    await showHUD(
      info?.title
        ? `${info.isPlaying ? "▶ Playing" : "⏸ Paused"} — ${info.title}`
        : "⏯ Play/Pause",
    );
  } catch {
    await showHUD("Sangeet isn't running");
  }
  return null;
}
