import { showHUD } from "@raycast/api";
import { getPlayerInfo, runAppleScript } from "./sangeet";

export default async function LikeTrack() {
  try {
    const before = await getPlayerInfo();
    await runAppleScript("like track");
    const after = await getPlayerInfo();
    const liked = after?.isLiked ?? (before ? !before.isLiked : true);
    await showHUD(
      after?.title
        ? `${liked ? "♥ Liked" : "Unliked"} — ${after.title}`
        : liked
          ? "♥ Liked"
          : "Unliked",
    );
  } catch {
    await showHUD("Sangeet isn't running");
  }
  return null;
}
