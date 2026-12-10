import {
  Action,
  ActionPanel,
  Icon,
  Image,
  List,
  showHUD,
  Keyboard,
} from "@raycast/api";
import { useEffect, useState } from "react";
import {
  formatPosition,
  getPlayerInfo,
  openDeepLink,
  runAppleScript,
  type PlayerInfo,
} from "./sangeet";

export default function NowPlaying() {
  const [info, setInfo] = useState<PlayerInfo | null>(null);
  const [isLoading, setIsLoading] = useState(true);

  async function reload() {
    setIsLoading(true);
    try {
      setInfo(await getPlayerInfo());
    } finally {
      setIsLoading(false);
    }
  }

  useEffect(() => {
    void reload();
  }, []);

  async function control(command: string, hud: string) {
    try {
      await runAppleScript(command);
      await showHUD(hud);
    } catch {
      await showHUD("Sangeet isn't running");
    } finally {
      await reload();
    }
  }

  const position = formatPosition(info?.position, info?.duration);
  const accessories = [
    info?.isLiked ? { text: "♥ Liked" } : {},
    info?.volume !== undefined ? { text: `${Math.round(info.volume)}%` } : {},
    position ? { text: position } : {},
  ].filter((accessory) => "text" in accessory && Boolean(accessory.text));

  return (
    <List isLoading={isLoading} searchBarPlaceholder="Sangeet">
      {!info ? (
        <List.EmptyView
          icon={Icon.Music}
          title="Nothing playing"
          description="Open Sangeet and start a track, or search for something to play."
          actions={
            <ActionPanel>
              <Action
                title="Open Sangeet"
                icon={Icon.Play}
                onAction={async () => {
                  await openDeepLink(
                    "sangeet://open?url=" +
                      encodeURIComponent("https://music.youtube.com"),
                  );
                }}
              />
              <Action
                title="Identify Nearby Song"
                icon={Icon.Waveform}
                shortcut={{ modifiers: ["cmd", "shift"], key: "i" }}
                onAction={async () => {
                  await openDeepLink("sangeet://identify");
                }}
              />
            </ActionPanel>
          }
        />
      ) : (
        <List.Item
          id={info.videoId ?? "now-playing"}
          icon={{
            source: info.artworkURL ?? Icon.Music,
            mask: Image.Mask.RoundedRectangle,
          }}
          title={`${info.isPlaying ? "▶" : "⏸"} ${info.title ?? "Unknown track"}`}
          subtitle={
            [info.artist, info.album].filter(Boolean).join(" • ") || undefined
          }
          accessories={accessories}
          actions={
            <ActionPanel>
              <Action
                title={info.isPlaying ? "Pause" : "Play"}
                icon={info.isPlaying ? Icon.Pause : Icon.Play}
                onAction={() =>
                  control(
                    "playpause",
                    `${info.isPlaying ? "⏸ Paused" : "▶ Playing"} — ${info.title ?? ""}`,
                  )
                }
              />
              <Action
                title="Next Track"
                icon={Icon.Forward}
                shortcut={{ modifiers: ["cmd"], key: "arrowRight" }}
                onAction={() => control("next track", "⏭ Next track")}
              />
              <Action
                title="Previous Track"
                icon={Icon.Rewind}
                shortcut={{ modifiers: ["cmd"], key: "arrowLeft" }}
                onAction={() => control("previous track", "⏮ Previous track")}
              />
              <Action
                title={info.isLiked ? "Unlike Track" : "Like Track"}
                icon={Icon.Heart}
                shortcut={{ modifiers: ["cmd"], key: "l" }}
                onAction={() =>
                  control(
                    "like track",
                    `${info.isLiked ? "Unliked" : "♥ Liked"} — ${info.title ?? ""}`,
                  )
                }
              />
              <Action
                title="Identify Nearby Song"
                icon={Icon.Waveform}
                shortcut={{ modifiers: ["cmd", "shift"], key: "i" }}
                onAction={async () => {
                  await openDeepLink("sangeet://identify");
                }}
              />
              <Action
                title="Open Sangeet"
                icon={Icon.AppWindow}
                onAction={async () => {
                  await openDeepLink(
                    info.videoId
                      ? "sangeet://play?v=" + encodeURIComponent(info.videoId)
                      : "sangeet://open?url=" +
                          encodeURIComponent("https://music.youtube.com"),
                  );
                }}
              />
              {info.videoId ? (
                <Action.CopyToClipboard
                  title="Copy YouTube Music URL"
                  content={"https://music.youtube.com/watch?v=" + info.videoId}
                  shortcut={{ modifiers: ["cmd"], key: "c" }}
                />
              ) : null}
              <Action
                title="Refresh"
                icon={Icon.ArrowClockwise}
                shortcut={Keyboard.Shortcut.Common.Refresh}
                onAction={reload}
              />
            </ActionPanel>
          }
        />
      )}
    </List>
  );
}
