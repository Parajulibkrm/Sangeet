import CryptoKit
import Foundation
import Testing

@testable import Sangeet

@Suite(.serialized)
@MainActor
struct Stage2Tests {
    // MARK: - URLHandler

    @Test
    func urlHandlerParsesSongeetPlayURL() throws {
        let url = try #require(URL(string: "songeet://play?v=abc123"))
        #expect(URLHandler.parse(url) == .song(videoId: "abc123"))
    }

    @Test
    func urlHandlerParsesSongeetOpenURL() throws {
        let url = try #require(URL(string: "songeet://open?url=https%3A%2F%2Fmusic.youtube.com%2Fwatch%3Fv%3Dxyz789"))
        #expect(URLHandler.parse(url) == .song(videoId: "xyz789"))
    }

    @Test
    func urlHandlerParsesSongeetPlaylistURL() throws {
        let url = try #require(URL(string: "songeet://playlist?list=PL123"))
        #expect(URLHandler.parse(url) == .playlist(id: "PL123"))
    }

    @Test
    func urlHandlerParsesLegacyKasetPlayURL() throws {
        let url = try #require(URL(string: "kaset://play?v=abc123"))
        #expect(URLHandler.parse(url) == .song(videoId: "abc123"))
    }

    // MARK: - APICache

    @Test
    func apiCacheJSONRoundTrip() {
        let cache = APICache()
        let json: JSON = [
            "title": "Never Gonna Give You Up",
            "artist": "Rick Astley",
            "duration": 213,
            "live": false,
            "tags": ["pop", "80s"],
        ]
        cache.set("song:abc", json, ttl: 60)
        let fetched: JSON? = cache.get("song:abc", as: JSON.self)
        #expect(fetched == json)
    }

    @Test
    func apiCacheEvictsLeastRecentlyUsedPastMaxEntries() {
        let cache = APICache()
        for index in 0 ..< 16 {
            cache.set("k\(index)", "v\(index)", ttl: 60)
        }
        #expect(cache.count == 16)

        // Refresh k0 so k1 becomes the least-recently-used entry.
        let refreshed: String? = cache.get("k0", as: String.self)
        #expect(refreshed == "v0")

        cache.set("k16", "v16", ttl: 60)
        cache.set("k17", "v17", ttl: 60)

        #expect(cache.count == 16)
        let evicted: String? = cache.get("k1", as: String.self)
        #expect(evicted == nil)
        let kept: String? = cache.get("k0", as: String.self)
        #expect(kept == "v0")
        let newest: String? = cache.get("k17", as: String.self)
        #expect(newest == "v17")
    }

    @Test
    func apiCacheTrimForBackgroundKeepsAtMostFour() {
        let cache = APICache()
        for index in 0 ..< 10 {
            cache.set("t\(index)", "v\(index)", ttl: 60)
        }
        #expect(cache.count == 10)

        // Refresh t0 so it survives the trim alongside the most recent entries.
        let refreshed: String? = cache.get("t0", as: String.self)
        #expect(refreshed == "v0")

        cache.trimForBackground()

        #expect(cache.count <= 4)
        #expect(cache.count == 4)
        let kept: String? = cache.get("t0", as: String.self)
        #expect(kept == "v0")
        let newest: String? = cache.get("t9", as: String.self)
        #expect(newest == "v9")
    }

    // MARK: - SponsorBlockService

    @Test
    func sponsorBlockHashPrefixIsFourLowercaseHexCharsOfSHA256() {
        let prefix = SponsorBlockService.hashPrefix(for: "dQw4w9WgXcQ")
        #expect(prefix.count == 4)
        #expect(prefix.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(prefix == "5f6b")

        let digest = SHA256.hash(data: Data("dQw4w9WgXcQ".utf8))
        let expected = digest.prefix(2).map { String(format: "%02x", $0) }.joined()
        #expect(prefix == expected)
    }

    @Test
    func sponsorBlockParseHashResponseFiltersSortsAndDropsInvalid() throws {
        let fixture = """
        [
          {
            "videoID": "dQw4w9WgXcQ",
            "segments": [
              {"UUID": "b", "category": "sponsor", "segment": [60, 90], "actionType": "skip"},
              {"UUID": "a", "category": "intro", "segment": [0, 10], "actionType": "skip"},
              {"UUID": "c", "category": "sponsor", "segment": [120, 130], "actionType": "mute"},
              {"UUID": "d", "category": "not_a_category", "segment": [140, 150], "actionType": "skip"},
              {"UUID": "e", "category": "sponsor", "segment": [200, 190], "actionType": "skip"}
            ]
          },
          {
            "videoID": "otherVideo123",
            "segments": [
              {"UUID": "z", "category": "sponsor", "segment": [0, 5], "actionType": "skip"}
            ]
          }
        ]
        """
        let segments = SponsorBlockService.parseHashResponse(Data(fixture.utf8), videoId: "dQw4w9WgXcQ")

        #expect(segments.count == 2)
        #expect(segments.map(\.uuid) == ["a", "b"])
        #expect(segments.map(\.startTime) == [0, 60])
        #expect(segments.map(\.category) == [.intro, .sponsor])
    }

    @Test
    func sponsorBlockSegmentContainsRespectsEndMargin() {
        let segment = SponsorBlockSegment(uuid: "u1", category: .sponsor, startTime: 10, endTime: 20)
        #expect(segment.contains(10))
        #expect(segment.contains(15))
        #expect(segment.contains(19.64))
        #expect(!segment.contains(19.65))
        #expect(!segment.contains(19.9))
        #expect(!segment.contains(9.99))
    }

    // MARK: - MixTracklistParser

    @Test
    func mixTracklistParserExtractsChaptersFromNextResponse() throws {
        let fixture = ##"""
        {
          "engagementPanels": [
            {
              "engagementPanelSectionListRenderer": {
                "panelIdentifier": "engagement-panel-video-description-chapters",
                "content": {
                  "macroMarkersListRenderer": {
                    "contents": [
                      {
                        "macroMarkersListItemRenderer": {
                          "title": {
                            "simpleText": "Artist One - Opening Track",
                            "runs": [{"text": "Artist One - Opening Track"}]
                          },
                          "timeDescription": {
                            "simpleText": "0:00",
                            "runs": [{"text": "0:00"}]
                          }
                        }
                      },
                      {
                        "macroMarkersListItemRenderer": {
                          "title": {
                            "simpleText": "Artist Two - Second Track",
                            "runs": [{"text": "Artist Two - Second Track"}]
                          },
                          "timeDescription": {
                            "simpleText": "3:24",
                            "runs": [{"text": "3:24"}]
                          }
                        }
                      },
                      {
                        "macroMarkersListItemRenderer": {
                          "title": {
                            "simpleText": "Artist Three - Third Track",
                            "runs": [{"text": "Artist Three - Third Track"}]
                          },
                          "timeDescription": {
                            "simpleText": "7:05",
                            "runs": [{"text": "7:05"}]
                          }
                        }
                      },
                      {
                        "macroMarkersListItemRenderer": {
                          "title": {
                            "simpleText": "Artist Four - Closing Track",
                            "runs": [{"text": "Artist Four - Closing Track"}]
                          },
                          "timeDescription": {
                            "simpleText": "10:31",
                            "runs": [{"text": "10:31"}]
                          }
                        }
                      }
                    ]
                  }
                }
              }
            }
          ]
        }
        """##
        let json = try JSON(data: Data(fixture.utf8))
        let tracklist = try #require(
            MixTracklistParser.parseNextResponse(json, videoId: "mixVideo123"),
            "expected a chapter tracklist from the engagementPanels fixture"
        )

        #expect(tracklist.videoId == "mixVideo123")
        #expect(tracklist.source == .chapters)
        #expect(tracklist.isMix)
        #expect(tracklist.entries.count == 4)
        #expect(tracklist.entries.map(\.startTime) == [0, 204, 425, 631])
        #expect(tracklist.entries.map(\.title) == ["Opening Track", "Second Track", "Third Track", "Closing Track"])
        #expect(tracklist.entries.map(\.artist) == ["Artist One", "Artist Two", "Artist Three", "Artist Four"])
    }

    @Test
    func mixTracklistParserReturnsNilWithoutChapters() {
        #expect(MixTracklistParser.parseNextResponse(.object([:]), videoId: "mixVideo123") == nil)
    }

    // MARK: - ResolvedStream.qualityDescription

    private func makeStream(source: StreamSource, bitrateKbps: Int? = nil, codecLabel: String? = nil) -> ResolvedStream {
        ResolvedStream(
            videoId: "dQw4w9WgXcQ",
            audioURL: URL(string: "https://example.com/audio")!,
            videoURL: nil,
            isHLS: source == .visionOSHLS,
            userAgent: "test-agent",
            headers: [:],
            durationSeconds: 213,
            loudnessDB: nil,
            source: source,
            tracking: nil,
            hasVideo: false,
            title: nil,
            artist: nil,
            thumbnailURL: nil,
            bitrateKbps: bitrateKbps,
            codecLabel: codecLabel
        )
    }

    @Test
    func resolvedStreamQualityDescriptionForWebMusic() {
        #expect(self.makeStream(source: .webMusic, bitrateKbps: 256, codecLabel: "AAC").qualityDescription == "AAC 256 kbps · Premium")
    }

    @Test
    func resolvedStreamQualityDescriptionForVisionOS() {
        #expect(self.makeStream(source: .visionOS, bitrateKbps: 128, codecLabel: "AAC").qualityDescription == "AAC 128 kbps")
    }

    @Test
    func resolvedStreamQualityDescriptionForVisionOSHLS() {
        #expect(self.makeStream(source: .visionOSHLS).qualityDescription == "HLS AAC · HLS")
    }
}
