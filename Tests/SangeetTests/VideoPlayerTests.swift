import CoreGraphics
import Foundation
import Testing
@testable import Sangeet

@Suite
struct VideoPlayerTests {
    @Test
    func hlsManifestQualityLevelsParseInDescendingOrder() {
        let manifest = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=300694,CODECS="avc1.4D4015,mp4a.40.5",RESOLUTION=426x240
        https://example.com/240.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=1248435,CODECS="avc1.4D401F,mp4a.40.2",RESOLUTION=1280x720
        https://example.com/720.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=4688074,CODECS="avc1.640028,mp4a.40.2",RESOLUTION=1920x1080
        https://example.com/1080.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=4688074,CODECS="vp09.00.40.08,mp4a.40.2",RESOLUTION=1920x1080
        https://example.com/1080-vp9.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=610616,CODECS="avc1.4D401E,mp4a.40.2",RESOLUTION=640x360
        https://example.com/360.m3u8
        """
        let levels = VideoStreamResolver.qualityLevels(fromHLSManifest: manifest)
        #expect(levels == ["hd1080", "hd720", "medium", "small", "auto"])
    }

    @Test
    func maxResolutionMapsYouTubeQualityLevels() {
        #expect(VideoStreamResolver.maxResolution(forQualityLevel: "hd2160") == CGSize(width: 3840, height: 2160))
        #expect(VideoStreamResolver.maxResolution(forQualityLevel: "hd1080") == CGSize(width: 1920, height: 1080))
        #expect(VideoStreamResolver.maxResolution(forQualityLevel: "hd720") == CGSize(width: 1280, height: 720))
        #expect(VideoStreamResolver.maxResolution(forQualityLevel: "medium") == CGSize(width: 640, height: 360))
        #expect(VideoStreamResolver.maxResolution(forQualityLevel: "auto") == CGSize(width: 0, height: 0))
    }

    @Test(.timeLimit(.minutes(2)))
    func liveResolveVideoReturnsHLSWithStoryboardAndQualities() async throws {
        let stream = try await VideoStreamResolver.shared.resolveVideo(
            videoId: "dQw4w9WgXcQ",
            authProvider: { nil }
        )
        #expect(stream.videoId == "dQw4w9WgXcQ")
        #expect(stream.isHLS)
        #expect(stream.streamURL.host?.contains("googlevideo.com") == true)
        #expect((stream.durationSeconds ?? 0) > 180)
        #expect(stream.storyboardSpec != nil)
        #expect(stream.qualityLevels.contains("hd720") || stream.qualityLevels.contains("hd1080"))
    }

    @Test
    func audibleTrackMatchingSwitchesToDubAndBackToOriginalAccurately() {
        let tracks = [
            YouTubeAudioTrack(id: "ar.3", displayName: "Arabic", isOriginal: false, isAutoDubbed: false),
            YouTubeAudioTrack(id: "es.3", displayName: "Spanish", isOriginal: false, isAutoDubbed: false),
            YouTubeAudioTrack(id: "fr.3", displayName: "French", isOriginal: false, isAutoDubbed: false),
            YouTubeAudioTrack(id: "hi.3", displayName: "Hindi", isOriginal: false, isAutoDubbed: false),
            YouTubeAudioTrack(id: "pa.3", displayName: "Punjabi", isOriginal: false, isAutoDubbed: false),
            YouTubeAudioTrack(id: "pt.3", displayName: "Portuguese", isOriginal: false, isAutoDubbed: false),
            YouTubeAudioTrack(id: "zh-Hans.3", displayName: "Chinese (Simplified)", isOriginal: false, isAutoDubbed: false),
            YouTubeAudioTrack(id: "en-US.4", displayName: "English (US) original", isOriginal: true, isAutoDubbed: false),
        ]
        let hlsOptions: [NativeYouTubePlayer.AudibleOptionDescriptor] = [
            .init(extendedLanguageTag: "ar", displayName: "العربية - dubbed"),
            .init(extendedLanguageTag: "pa", displayName: "pa - dubbed"),
            .init(extendedLanguageTag: "es", displayName: "Español - dubbed"),
            .init(extendedLanguageTag: "fr", displayName: "Français - dubbed"),
            .init(extendedLanguageTag: "hi", displayName: "हिन्दी - dubbed"),
            .init(extendedLanguageTag: "pt", displayName: "Português - dubbed"),
            .init(extendedLanguageTag: "zh-Hans", displayName: "简体中文 - dubbed"),
            .init(extendedLanguageTag: "en-US", displayName: "American English - original"),
        ]

        // Switch to Hindi, then back to English (US) original
        #expect(NativeYouTubePlayer.bestMatchingAudibleIndex(for: "hi.3", tracks: tracks, in: hlsOptions) == 4)
        #expect(NativeYouTubePlayer.bestMatchingAudibleIndex(for: "en-US.4", tracks: tracks, in: hlsOptions) == 7)

        // Ensure Spanish ("s-pa-nish") does NOT match Punjabi ("pa") and Portuguese ("portugu-es-e") does NOT match Spanish ("es")
        #expect(NativeYouTubePlayer.bestMatchingAudibleIndex(for: "es.3", tracks: tracks, in: hlsOptions) == 2)
        #expect(NativeYouTubePlayer.bestMatchingAudibleIndex(for: "pt.3", tracks: tracks, in: hlsOptions) == 5)
        #expect(NativeYouTubePlayer.bestMatchingAudibleIndex(for: "fr.3", tracks: tracks, in: hlsOptions) == 3)
        #expect(NativeYouTubePlayer.bestMatchingAudibleIndex(for: "zh-Hans.3", tracks: tracks, in: hlsOptions) == 6)

        // Reverse matching for active checkmark
        #expect(NativeYouTubePlayer.matchingAudioTrack(selected: hlsOptions[7], tracks: tracks)?.id == "en-US.4")
        #expect(NativeYouTubePlayer.matchingAudioTrack(selected: hlsOptions[4], tracks: tracks)?.id == "hi.3")
        #expect(NativeYouTubePlayer.matchingAudioTrack(selected: hlsOptions[2], tracks: tracks)?.id == "es.3")

        // Fallback when stream.audioTracks is empty (synthesized from HLS options)
        #expect(NativeYouTubePlayer.bestMatchingAudibleIndex(for: "en-US", tracks: [], in: hlsOptions) == 7)
        #expect(NativeYouTubePlayer.bestMatchingAudibleIndex(for: "hi", tracks: [], in: hlsOptions) == 4)
    }

    @Test
    func audibleTrackMatchingDistinguishesSameLanguageOriginalVsDubbed() {
        let tracks = [
            YouTubeAudioTrack(id: "en.3", displayName: "English (auto-dubbed)", isOriginal: false, isAutoDubbed: true),
            YouTubeAudioTrack(id: "en.4", displayName: "English original", isOriginal: true, isAutoDubbed: false),
        ]
        let hlsOptions: [NativeYouTubePlayer.AudibleOptionDescriptor] = [
            .init(extendedLanguageTag: "en", displayName: "English - dubbed"),
            .init(extendedLanguageTag: "en", displayName: "English - original"),
        ]
        #expect(NativeYouTubePlayer.bestMatchingAudibleIndex(for: "en.3", tracks: tracks, in: hlsOptions) == 0)
        #expect(NativeYouTubePlayer.bestMatchingAudibleIndex(for: "en.4", tracks: tracks, in: hlsOptions) == 1)
    }
}
