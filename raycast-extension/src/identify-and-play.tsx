import { closeMainWindow, showHUD } from "@raycast/api";
import { openDeepLink } from "./sangeet";

export default async function IdentifyAndPlay() {
  await openDeepLink("sangeet://identify?autoplay=1");
  await closeMainWindow();
  await showHUD("🎵 Listening & will auto-play…");
  return null;
}
