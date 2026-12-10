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
import { searchYouTubeMusic, type MusicSearchResult } from "./innertube";
import {
  openDeepLink,
  openMusicSearchInSangeet,
  playMusicInSangeet,
} from "./sangeet";

type Filter = "songs" | "videos" | "all";

export default function SearchMusic() {
  const [searchText, setSearchText] = useState("");
  const [filter, setFilter] = useState<Filter>("songs");
  const [results, setResults] = useState<MusicSearchResult[]>([]);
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

    searchYouTubeMusic(query, filter, controller.signal)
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
  }, [searchText, filter]);

  return (
    <List
      isLoading={isLoading}
      searchText={searchText}
      onSearchTextChange={setSearchText}
      searchBarPlaceholder="Search songs on YouTube Music…"
      throttle={true}
      searchBarAccessory={
        <List.Dropdown
          tooltip="Filter"
          value={filter}
          onChange={(value) => setFilter(value as Filter)}
        >
          <List.Dropdown.Item title="Songs" value="songs" />
          <List.Dropdown.Item title="Videos" value="videos" />
          <List.Dropdown.Item title="All" value="all" />
        </List.Dropdown>
      }
    >
      {!searchText.trim() ? (
        <List.EmptyView
          icon={Icon.MagnifyingGlass}
          title="Type to search YouTube Music"
          description="Results appear as you type. Press Enter on a result to play it in Sangeet."
        />
      ) : error ? (
        <List.EmptyView
          icon={Icon.ExclamationMark}
          title="Search failed"
          description={error}
        />
      ) : (
        results.map((item) => (
          <List.Item
            key={item.videoId}
            id={item.videoId}
            icon={{
              source: item.thumbnailUrl ?? Icon.Music,
              mask: Image.Mask.RoundedRectangle,
            }}
            title={item.title}
            subtitle={item.artist}
            accessories={[
              item.album ? { text: item.album } : {},
              item.duration ? { text: item.duration } : {},
            ].filter(
              (accessory) => "text" in accessory && Boolean(accessory.text),
            )}
            actions={
              <ActionPanel>
                <Action
                  title="Play in Sangeet"
                  icon={Icon.Play}
                  onAction={async () => {
                    await playMusicInSangeet(item.videoId);
                    await closeMainWindow();
                    await showHUD("▶ " + item.title);
                  }}
                />
                <Action
                  title="Open Search in Sangeet"
                  icon={Icon.MagnifyingGlass}
                  shortcut={Keyboard.Shortcut.Common.Open}
                  onAction={async () => {
                    await openMusicSearchInSangeet(
                      searchText.trim() || item.title,
                    );
                    await closeMainWindow();
                  }}
                />
                <Action.CopyToClipboard
                  title="Copy YouTube Music URL"
                  content={"https://music.youtube.com/watch?v=" + item.videoId}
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
