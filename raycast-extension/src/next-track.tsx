import { showHUD } from "@raycast/api";
import { runAppleScript } from "./sangeet";

export default async function NextTrack() {
  try {
    await runAppleScript("next track");
    await showHUD("⏭ Next track");
  } catch {
    await showHUD("Sangeet isn't running");
  }
  return null;
}
