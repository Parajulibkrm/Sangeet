import { execFile } from "child_process";

export interface PlayerInfo {
  isPlaying: boolean;
  title?: string;
  artist?: string;
  album?: string;
  position?: number;
  duration?: number;
  volume?: number;
  isLiked?: boolean;
  likeStatus?: string;
  videoId?: string;
  artworkURL?: string;
  channel?: string;
}

function execFileAsync(file: string, args: string[]): Promise<string> {
  return new Promise((resolve, reject) => {
    execFile(file, args, (error, stdout) => {
      if (error) reject(error);
      else resolve(stdout);
    });
  });
}

export async function openDeepLink(url: string): Promise<void> {
  await execFileAsync("open", [url]);
}

export async function playMusicInSangeet(videoId: string): Promise<void> {
  await openDeepLink("sangeet://play?v=" + encodeURIComponent(videoId));
}

export async function playYouTubeInSangeet(videoId: string): Promise<void> {
  await openDeepLink(
    "sangeet://open?url=" +
      encodeURIComponent("https://www.youtube.com/watch?v=" + videoId),
  );
}

export async function openMusicSearchInSangeet(query: string): Promise<void> {
  await openDeepLink("sangeet://search?q=" + encodeURIComponent(query));
}

export async function openYouTubeSearchInSangeet(query: string): Promise<void> {
  await openDeepLink("sangeet://search-youtube?q=" + encodeURIComponent(query));
}

export async function runAppleScript(command: string): Promise<string> {
  return execFileAsync("osascript", [
    "-e",
    'tell application "Sangeet" to ' + command,
  ]);
}

/** Current player state, or `null` when Sangeet isn't running / nothing is playing. */
export async function getPlayerInfo(): Promise<PlayerInfo | null> {
  let stdout: string;
  try {
    stdout = await runAppleScript("get player info");
  } catch {
    return null;
  }

  let data: Record<string, unknown>;
  try {
    const parsed: unknown = JSON.parse(stdout.trim());
    if (!parsed || typeof parsed !== "object") return null;
    data = parsed as Record<string, unknown>;
  } catch {
    return null;
  }

  const track =
    data.currentTrack && typeof data.currentTrack === "object"
      ? (data.currentTrack as Record<string, unknown>)
      : undefined;
  const video =
    data.video && typeof data.video === "object"
      ? (data.video as Record<string, unknown>)
      : undefined;

  const str = (value: unknown): string | undefined =>
    typeof value === "string" && value.length > 0 ? value : undefined;
  const num = (value: unknown): number | undefined =>
    typeof value === "number" && Number.isFinite(value) ? value : undefined;

  const title = str(track?.name) ?? str(track?.title) ?? str(video?.title);
  if (!title) return null;

  const likeStatus = str(data.likeStatus);
  return {
    isPlaying: Boolean(data.isPlaying ?? video?.isPlaying),
    title,
    artist: str(track?.artist) ?? str(video?.channel),
    album: str(track?.album),
    position: num(data.position) ?? num(video?.position),
    duration:
      num(data.duration) ?? num(track?.duration) ?? num(video?.duration),
    volume: num(data.volume),
    isLiked: likeStatus === "liked",
    likeStatus,
    videoId: str(track?.videoId) ?? str(video?.videoId),
    artworkURL: str(track?.artworkURL),
    channel: str(video?.channel),
  };
}

export function formatPosition(
  position?: number,
  duration?: number,
): string | undefined {
  if (position === undefined && duration === undefined) return undefined;
  const format = (seconds: number): string => {
    const total = Math.max(0, Math.floor(seconds));
    const minutes = Math.floor(total / 60);
    const secs = total % 60;
    return `${minutes}:${String(secs).padStart(2, "0")}`;
  };
  if (position !== undefined && duration !== undefined) {
    return `${format(position)} / ${format(duration)}`;
  }
  return format((position ?? duration) as number);
}
