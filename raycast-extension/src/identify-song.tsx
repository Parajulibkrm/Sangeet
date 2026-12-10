import { closeMainWindow, showHUD } from "@raycast/api";
import { openDeepLink } from "./sangeet";

export default async function IdentifySong() {
  await openDeepLink("sangeet://identify");
  await closeMainWindow();
  await showHUD("🎙️ Listening in background…");
  return null;
}
