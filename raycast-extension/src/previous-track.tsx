import { showHUD } from "@raycast/api";
import { runAppleScript } from "./sangeet";

export default async function PreviousTrack() {
  try {
    await runAppleScript("previous track");
    await showHUD("⏮ Previous track");
  } catch {
    await showHUD("Sangeet isn't running");
  }
  return null;
}
