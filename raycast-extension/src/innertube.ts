/**
 * Zero-dependency InnerTube client for YouTube Music & YouTube search.
 * Uses the public anonymous web clients — no API keys or auth required.
 */

export interface MusicSearchResult {
  videoId: string;
  title: string;
  artist: string;
  album?: string;
  duration?: string;
  thumbnailUrl?: string;
  kind: "song" | "video";
}

export interface YouTubeVideoResult {
  videoId: string;
  title: string;
  channel: string;
  duration?: string;
  views?: string;
  thumbnailUrl?: string;
}

const USER_AGENT =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

const DURATION_RE = /^\d{1,3}:\d{2}(:\d{2})?$/;
const TYPE_LABELS = new Set([
  "Song",
  "Video",
  "Podcast",
  "Profile",
  "Artist",
  "Album",
  "Playlist",
  "Single",
  "EP",
]);

type Json = Record<string, unknown>;

function isObject(value: unknown): value is Json {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function asObject(value: unknown): Json {
  return isObject(value) ? value : {};
}

function asArray(value: unknown): unknown[] {
  return Array.isArray(value) ? value : [];
}

/** Text from a `{ runs: [...] }` / `{ simpleText }` node. */
function runsText(node: unknown): string {
  const obj = asObject(node);
  if (typeof obj.simpleText === "string") return obj.simpleText;
  const runs = asArray(obj.runs);
  if (runs.length > 0) {
    return runs
      .map((run) =>
        typeof asObject(run).text === "string"
          ? (asObject(run).text as string)
          : "",
      )
      .join("");
  }
  return "";
}

function runsList(node: unknown): string[] {
  const obj = asObject(node);
  return asArray(obj.runs)
    .map((run) => asObject(run).text)
    .filter((text): text is string => typeof text === "string");
}

function flexColumn(item: Json, index: number): Json {
  const columns = asArray(item.flexColumns);
  const column = asObject(columns[index]);
  return asObject(column.musicResponsiveListItemFlexColumnRenderer);
}

function flexColumnText(item: Json, index: number): string {
  return runsText(asObject(flexColumn(item, index).text));
}

function flexColumnRuns(item: Json, index: number): string[] {
  return runsList(asObject(flexColumn(item, index).text));
}

function watchVideoId(endpoint: unknown): string | undefined {
  const videoId = asObject(asObject(asObject(endpoint).watchEndpoint)).videoId;
  return typeof videoId === "string" && videoId.length > 0
    ? videoId
    : undefined;
}

function extractVideoId(item: Json): string | undefined {
  const playlistVideoId = asObject(item.playlistItemData).videoId;
  if (typeof playlistVideoId === "string" && playlistVideoId)
    return playlistVideoId;

  // Overlay play button.
  const overlay = asObject(
    asObject(item.overlay).musicItemThumbnailOverlayRenderer,
  );
  const playButton = asObject(
    asObject(asObject(overlay.content).musicPlayButtonRenderer)
      .playNavigationEndpoint,
  );
  const overlayId = watchVideoId(playButton);
  if (overlayId) return overlayId;

  // Item-level navigation endpoint (card shelf top result).
  const itemNavId = watchVideoId(asObject(item.navigationEndpoint));
  if (itemNavId) return itemNavId;

  // First flex column's first run navigation endpoint.
  const firstColumn = flexColumn(item, 0);
  const runs = asArray(asObject(firstColumn.text).runs);
  for (const run of runs) {
    const id = watchVideoId(asObject(run).navigationEndpoint);
    if (id) return id;
  }
  const columnNavId = watchVideoId(asObject(firstColumn).navigationEndpoint);
  if (columnNavId) return columnNavId;

  // Card shelf play button renderer inside the item itself.
  const cardPlay = asObject(
    asObject(item.musicPlayButtonRenderer).playNavigationEndpoint,
  );
  return watchVideoId(cardPlay);
}

interface Thumbnail {
  url: string;
  width: number;
}

function pickThumbnail(thumbnails: unknown[]): string | undefined {
  let best: Thumbnail | undefined;
  for (const entry of thumbnails) {
    const thumb = asObject(entry);
    if (typeof thumb.url !== "string" || !thumb.url) continue;
    const width = typeof thumb.width === "number" ? thumb.width : 0;
    if (!best || width >= best.width) best = { url: thumb.url, width };
  }
  return best?.url;
}

function extractThumbnail(item: Json): string | undefined {
  const thumbnail = asObject(item.thumbnail);
  const musicThumb = asObject(
    asObject(thumbnail.musicThumbnailRenderer).thumbnail,
  );
  const fromMusic = pickThumbnail(asArray(musicThumb.thumbnails));
  if (fromMusic) return fromMusic;

  const cropped = asObject(
    asObject(thumbnail.croppedSquareThumbnailRenderer).thumbnail,
  );
  const fromCropped = pickThumbnail(asArray(cropped.thumbnails));
  if (fromCropped) return fromCropped;

  return pickThumbnail(asArray(thumbnail.thumbnails));
}

interface SplitMeta {
  artist: string;
  album?: string;
  duration?: string;
  kind: "song" | "video";
}

/** Parse "Song • Artist • Album • 3:45" style run lists. */
function splitMeta(parts: string[]): SplitMeta {
  const segments = parts
    .join("")
    .split(" • ")
    .map((part) => part.trim())
    .filter(Boolean);

  let kind: "song" | "video" = "song";
  if (segments.length > 0 && TYPE_LABELS.has(segments[0])) {
    if (segments[0] === "Video") kind = "video";
    segments.shift();
  }

  let duration: string | undefined;
  const last = segments[segments.length - 1];
  if (last && DURATION_RE.test(last)) duration = segments.pop();

  const artist = segments.shift() ?? "";
  const album = segments.length > 0 ? segments.join(" • ") : undefined;
  return { artist, album: album || undefined, duration, kind };
}

function parseListItem(item: Json): MusicSearchResult | undefined {
  const videoId = extractVideoId(item);
  if (!videoId) return undefined;
  const title = flexColumnText(item, 0).trim();
  if (!title) return undefined;
  const meta = splitMeta(flexColumnRuns(item, 1));
  return {
    videoId,
    title,
    artist: meta.artist,
    album: meta.album,
    duration: meta.duration,
    thumbnailUrl: extractThumbnail(item),
    kind: meta.kind,
  };
}

function parseCardShelf(card: Json): MusicSearchResult | undefined {
  const videoId = extractVideoId(card);
  if (!videoId) return undefined;
  const title = runsText(card.title).trim();
  if (!title) return undefined;
  const meta = splitMeta(runsList(card.subtitle));
  return {
    videoId,
    title,
    artist: meta.artist,
    album: meta.album,
    duration: meta.duration,
    thumbnailUrl: extractThumbnail(card),
    kind: meta.kind,
  };
}

/** Depth-first walk collecting musicResponsiveListItemRenderer / musicCardShelfRenderer nodes. */
function collectMusicItems(
  node: unknown,
  out: Json[],
  seen: Set<unknown>,
): void {
  if (!node || typeof node !== "object" || seen.has(node)) return;
  seen.add(node);
  if (Array.isArray(node)) {
    for (const entry of node) collectMusicItems(entry, out, seen);
    return;
  }
  const obj = node as Json;
  if (isObject(obj.musicResponsiveListItemRenderer))
    out.push(obj.musicResponsiveListItemRenderer);
  if (isObject(obj.musicCardShelfRenderer))
    out.push(obj.musicCardShelfRenderer);
  for (const value of Object.values(obj)) collectMusicItems(value, out, seen);
}

export async function searchYouTubeMusic(
  query: string,
  filter: "songs" | "videos" | "all",
  signal?: AbortSignal,
): Promise<MusicSearchResult[]> {
  const params =
    filter === "songs"
      ? "EgWKAQIIAWoKEAMQBBAJEAoQBQ%3D%3D"
      : filter === "videos"
        ? "EgWKAQIQAWoKEAMQBBAJEAoQBQ%3D%3D"
        : undefined;

  const response = await fetch(
    "https://music.youtube.com/youtubei/v1/search?prettyPrint=false",
    {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Origin: "https://music.youtube.com",
        Referer: "https://music.youtube.com/",
        "User-Agent": USER_AGENT,
      },
      body: JSON.stringify({
        query,
        ...(params ? { params } : {}),
        context: {
          client: {
            clientName: "WEB_REMIX",
            clientVersion: "1.20251120.01.00",
            hl: "en",
            gl: "US",
          },
        },
      }),
      signal,
    },
  );

  if (!response.ok)
    throw new Error(`YouTube Music search failed (${response.status})`);
  const data = (await response.json()) as Json;

  const contents = asObject(
    asObject(data.contents).tabbedSearchResultsRenderer,
  );
  const tabs = asArray(contents.tabs);
  const firstTabContent = asObject(
    asObject(asObject(asObject(tabs[0]).tabRenderer).content)
      .sectionListRenderer,
  ).contents;

  const candidates: Json[] = [];
  const seen = new Set<unknown>();

  if (Array.isArray(firstTabContent)) {
    for (const section of firstTabContent) {
      const sectionObj = asObject(section);
      if (isObject(sectionObj.musicCardShelfRenderer)) {
        candidates.push(sectionObj.musicCardShelfRenderer);
      }
      const shelf = asObject(sectionObj.musicShelfRenderer);
      for (const entry of asArray(shelf.contents)) {
        const item = asObject(entry).musicResponsiveListItemRenderer;
        if (isObject(item)) candidates.push(item);
      }
    }
  }

  // Fallback / supplement: walk the whole tabbed results tree for any items
  // the structured path above might have missed.
  if (candidates.length === 0) {
    collectMusicItems(contents, candidates, seen);
  } else {
    const collected: Json[] = [];
    collectMusicItems(contents, collected, seen);
    const known = new Set(candidates);
    for (const item of collected) {
      if (!known.has(item)) candidates.push(item);
    }
  }

  const results: MusicSearchResult[] = [];
  const seenIds = new Set<string>();
  for (const candidate of candidates) {
    const parsed =
      isObject(candidate.title) && "runs" in candidate && !candidate.flexColumns
        ? parseCardShelf(candidate)
        : parseListItem(candidate);
    if (!parsed || seenIds.has(parsed.videoId)) continue;
    seenIds.add(parsed.videoId);
    results.push(parsed);
  }
  return results;
}

function collectVideoRenderers(
  node: unknown,
  out: Json[],
  seen: Set<unknown>,
): void {
  if (!node || typeof node !== "object" || seen.has(node)) return;
  seen.add(node);
  if (Array.isArray(node)) {
    for (const entry of node) collectVideoRenderers(entry, out, seen);
    return;
  }
  const obj = node as Json;
  if (isObject(obj.videoRenderer)) out.push(obj.videoRenderer);
  for (const value of Object.values(obj))
    collectVideoRenderers(value, out, seen);
}

export async function searchYouTubeVideos(
  query: string,
  signal?: AbortSignal,
): Promise<YouTubeVideoResult[]> {
  const response = await fetch(
    "https://www.youtube.com/youtubei/v1/search?prettyPrint=false",
    {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Origin: "https://www.youtube.com",
        Referer: "https://www.youtube.com/",
        "User-Agent": USER_AGENT,
      },
      body: JSON.stringify({
        query,
        context: {
          client: {
            clientName: "WEB",
            clientVersion: "2.20251120.01.00",
            hl: "en",
            gl: "US",
          },
        },
      }),
      signal,
    },
  );

  if (!response.ok)
    throw new Error(`YouTube search failed (${response.status})`);
  const data = (await response.json()) as unknown;

  const renderers: Json[] = [];
  collectVideoRenderers(data, renderers, new Set<unknown>());

  const results: YouTubeVideoResult[] = [];
  const seenIds = new Set<string>();
  for (const renderer of renderers) {
    const videoId = renderer.videoId;
    if (typeof videoId !== "string" || !videoId || seenIds.has(videoId))
      continue;
    const title = runsText(renderer.title).trim();
    if (!title) continue;
    seenIds.add(videoId);

    const thumbnails = asArray(asObject(renderer.thumbnail).thumbnails);
    const lengthText = asObject(renderer.lengthText).simpleText;
    const viewsText =
      asObject(renderer.shortViewCountText).simpleText ??
      asObject(renderer.viewCountText).simpleText;

    results.push({
      videoId,
      title,
      channel: runsText(renderer.ownerText).trim(),
      duration: typeof lengthText === "string" ? lengthText : undefined,
      views: typeof viewsText === "string" ? viewsText : undefined,
      thumbnailUrl: pickThumbnail(thumbnails),
    });
  }
  return results;
}
