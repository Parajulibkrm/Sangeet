import {
  Action,
  ActionPanel,
  closeMainWindow,
  Icon,
  Image,
  List,
  showHUD,
  Keyboard,
} from "@raycast/api";
import { useEffect, useState } from "react";
import { searchYouTubeVideos, type YouTubeVideoResult } from "./innertube";
import {
  openDeepLink,
  openYouTubeSearchInSangeet,
  playYouTubeInSangeet,
} from "./sangeet";

export default function SearchYouTube() {
  const [searchText, setSearchText] = useState("");
  const [results, setResults] = useState<YouTubeVideoResult[]>([]);
  const [isLoading, setIsLoading] = useState(false);
  const [error, setError] = useState<string | undefined>(undefined);

  useEffect(() => {
    const query = searchText.trim();
    if (!query) {
      setResults([]);
      setError(undefined);
      setIsLoading(false);
      return;
    }

    const controller = new AbortController();
    setIsLoading(true);

    searchYouTubeVideos(query, controller.signal)
      .then((items) => {
        setResults(items);
        setError(undefined);
      })
      .catch((err: unknown) => {
        if (controller.signal.aborted) return;
        setResults([]);
        setError(
          err instanceof Error
            ? err.message
            : "Search failed. Check your connection and try again.",
        );
      })
      .finally(() => {
        if (!controller.signal.aborted) setIsLoading(false);
      });

    return () => controller.abort();
  }, [searchText]);

  return (
    <List
      isLoading={isLoading}
      searchText={searchText}
      onSearchTextChange={setSearchText}
      searchBarPlaceholder="Search YouTube videos…"
      throttle={true}
    >
      {!searchText.trim() ? (
        <List.EmptyView
          icon={Icon.MagnifyingGlass}
          title="Type to search YouTube"
          description="Results appear as you type. Press Enter on a result to watch it in Sangeet."
        />
      ) : error ? (
        <List.EmptyView
          icon={Icon.ExclamationMark}
          title="Search failed"
          description={error}
        />
      ) : (
        results.map((video) => (
          <List.Item
            key={video.videoId}
            id={video.videoId}
            icon={{
              source: video.thumbnailUrl ?? Icon.Video,
              mask: Image.Mask.RoundedRectangle,
            }}
            title={video.title}
            subtitle={video.channel}
            accessories={[
              video.views ? { text: video.views } : {},
              video.duration ? { text: video.duration } : {},
            ].filter(
              (accessory) => "text" in accessory && Boolean(accessory.text),
            )}
            actions={
              <ActionPanel>
                <Action
                  title="Watch in Sangeet"
                  icon={Icon.Play}
                  onAction={async () => {
                    await playYouTubeInSangeet(video.videoId);
                    await closeMainWindow();
                    await showHUD("▶ " + video.title);
                  }}
                />
                <Action
                  title="Open Search in Sangeet"
                  icon={Icon.MagnifyingGlass}
                  shortcut={Keyboard.Shortcut.Common.Open}
                  onAction={async () => {
                    await openYouTubeSearchInSangeet(
                      searchText.trim() || video.title,
                    );
                    await closeMainWindow();
                  }}
                />
                <Action.CopyToClipboard
                  title="Copy YouTube URL"
                  content={"https://www.youtube.com/watch?v=" + video.videoId}
                  shortcut={{ modifiers: ["cmd"], key: "c" }}
                />
                <Action
                  title="Identify Nearby Song"
                  icon={Icon.Waveform}
                  shortcut={{ modifiers: ["cmd", "shift"], key: "i" }}
                  onAction={async () => {
                    await openDeepLink("sangeet://identify");
                    await closeMainWindow();
                  }}
                />
              </ActionPanel>
            }
          />
        ))
      )}
    </List>
  );
}
