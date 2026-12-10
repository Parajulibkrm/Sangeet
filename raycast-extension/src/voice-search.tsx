import { closeMainWindow } from "@raycast/api";
import { openDeepLink } from "./sangeet";

export default async function VoiceSearch() {
  await openDeepLink("sangeet://voice-search");
  await closeMainWindow();
  return null;
}
