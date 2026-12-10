import { closeMainWindow, showHUD } from "@raycast/api";
import { openDeepLink } from "./sangeet";

export default async function IdentifyMacAudio() {
  await openDeepLink("sangeet://identify?source=mac&autoplay=1");
  await closeMainWindow();
  await showHUD("🔊 Listening to Mac audio…");
  return null;
}
