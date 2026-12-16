import CoreAudio
import Foundation
import Testing

@testable import Sangeet

@Suite(.serialized)
struct Stage6AudioAndJamTests {
    // MARK: - Helpers

    private func parseJSONObject(_ text: String) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
        return try #require(object as? [String: Any])
    }

    private func messageKind(_ message: JamServerMessage) -> String {
        switch message {
        case .welcome:
            "welcome"
        case .members:
            "members"
        case .control:
            "control"
        case .state:
            "state"
        case .tick:
            "tick"
        case .req:
            "req"
        case .pong:
            "pong"
        case .error:
            "error"
        case .ended:
            "ended"
        default:
            "other"
        }
    }

    private func decode(_ json: String) throws -> JamServerMessage {
        try #require(JamServerMessage.decode(from: json))
    }

    private func makeSong(
        videoId: String = "dQw4w9WgXcQ",
        title: String = "Never Gonna Give You Up",
        thumbnailURL: URL? = URL(string: "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg")
    ) -> Song {
        Song(
            id: videoId,
            title: title,
            artists: [Artist.inline(name: "Rick Astley")],
            album: nil,
            duration: 213,
            thumbnailURL: thumbnailURL,
            videoId: videoId
        )
    }

    private func makeState(queue: [JamTrack], vid: String) -> JamRoomState {
        JamRoomState(
            queue: queue,
            index: 0,
            by: ["dQw4w9WgXcQ": "Sam"],
            owner: ["dQw4w9WgXcQ": "member-a"],
            entries: [],
            vid: vid,
            pos: 1200,
            playing: true
        )
    }

    /// A track exactly as ytm-rs puts it on the wire.
    private var trackJSON: String {
        #"{"id":"dQw4w9WgXcQ","title":"Never Gonna Give You Up","artists":[{"name":"Rick Astley","id":"UCuAXFkgswL7iFj2fTA2f3ng"}],"album":null,"duration":213,"thumbs":[{"url":"https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg","width":60,"height":60}],"track_nr":null,"plays":null}"#
    }

    private var stateJSON: String {
        #"{"queue":[\#(self.trackJSON)],"index":0,"by":{},"owner":{},"entries":[],"vid":"dQw4w9WgXcQ","pos":1200,"playing":true,"ts":1700000000000}"#
    }

    // MARK: - AudioOutputDeviceManager.shouldIncludeDevice

    @Test
    func shouldIncludeDeviceAcceptsRealOutputs() {
        #expect(AudioOutputDeviceManager.shouldIncludeDevice(uid: "BuiltInSpeakerDevice", outputChannels: 2))
        #expect(AudioOutputDeviceManager.shouldIncludeDevice(uid: "AppleHDA:BuiltInSpeaker", outputChannels: 1))
    }

    @Test
    func shouldIncludeDeviceRejectsNonOutputs() {
        // No output channels: an input-only (or the tap's) device.
        #expect(!AudioOutputDeviceManager.shouldIncludeDevice(uid: "BuiltInSpeakerDevice", outputChannels: 0))
        #expect(!AudioOutputDeviceManager.shouldIncludeDevice(uid: "BuiltInSpeakerDevice", outputChannels: -1))
        // No UID at all.
        #expect(!AudioOutputDeviceManager.shouldIncludeDevice(uid: "", outputChannels: 2))
        // Our own screen-capture tap must never show up as an output.
        #expect(!AudioOutputDeviceManager.shouldIncludeDevice(uid: "io.veez.sangeet.recog-tap.abc", outputChannels: 2))
        // Aggregate devices are containers, not endpoints.
        #expect(!AudioOutputDeviceManager.shouldIncludeDevice(uid: "CADefaultDeviceAggregate-1", outputChannels: 2))
    }

    // MARK: - AudioOutputDeviceManager.symbolName

    @Test
    func symbolNameMapsDevicesToSFSymbols() {
        let bluetooth = UInt32(kAudioDeviceTransportTypeBluetooth)
        let builtIn = UInt32(kAudioDeviceTransportTypeBuiltIn)
        let usb = UInt32(kAudioDeviceTransportTypeUSB)
        let hdmi = UInt32(kAudioDeviceTransportTypeHDMI)
        let airPlay = UInt32(kAudioDeviceTransportTypeAirPlay)

        // Wired headphones in the built-in jack.
        #expect(AudioOutputDeviceManager.symbolName(for: "Built-in Output", transportType: builtIn, isWiredHeadphones: true) == "headphones")
        // AirPods by name over Bluetooth.
        #expect(AudioOutputDeviceManager.symbolName(for: "AirPods Pro", transportType: bluetooth, isWiredHeadphones: false) == "airpodspro")
        #expect(AudioOutputDeviceManager.symbolName(for: "AirPods Max", transportType: bluetooth, isWiredHeadphones: false) == "airpodsmax")
        // A Bluetooth speaker (named as one) is a speaker, not headphones.
        #expect(AudioOutputDeviceManager.symbolName(for: "SoundLink Speaker", transportType: bluetooth, isWiredHeadphones: false) == "hifispeaker.fill")
        // Other AirPods fall back to the Pro symbol.
        #expect(AudioOutputDeviceManager.symbolName(for: "AirPods", transportType: bluetooth, isWiredHeadphones: false) == "airpodspro")
        // Built-in speakers (no headphones plugged in).
        #expect(AudioOutputDeviceManager.symbolName(for: "Built-in Output", transportType: builtIn, isWiredHeadphones: false) == "macbook")
        // USB DACs and interfaces.
        #expect(AudioOutputDeviceManager.symbolName(for: "USB DAC", transportType: usb, isWiredHeadphones: false) == "hifispeaker")
        // HDMI / DisplayPort go to a display.
        #expect(AudioOutputDeviceManager.symbolName(for: "HDMI", transportType: hdmi, isWiredHeadphones: false) == "display")
        // AirPlay targets.
        #expect(AudioOutputDeviceManager.symbolName(for: "Living Room AirPlay", transportType: airPlay, isWiredHeadphones: false) == "airplayaudio")
    }

    // MARK: - ListenTogetherConstants: codes

    @Test
    func generatedCodesAreValidAndRoundTripThroughJMForm() {
        for _ in 0 ..< 50 {
            let code = ListenTogetherConstants.generateCode()
            #expect(code.count == ListenTogetherConstants.codeLength)
            #expect(ListenTogetherConstants.normalizeCode(code) == code)
            // Morphe Music's form puts JM in front of the same 6 characters.
            #expect(ListenTogetherConstants.normalizeCode("JM\(code)") == code)
            #expect(ListenTogetherConstants.normalizeCode("JM\(code.prefix(2))-\(code.dropFirst(2))") == code)
        }
    }

    @Test
    func normalizeCodeAcceptsTypedInviteForms() {
        #expect(ListenTogetherConstants.normalizeCode(" abc-234 ") == "ABC234")
        #expect(ListenTogetherConstants.normalizeCode(" jmab-c234 ") == "ABC234")
        #expect(ListenTogetherConstants.normalizeCode("JMABC234") == "ABC234")
        // A plain code may itself start with JM (it is only 6 characters).
        #expect(ListenTogetherConstants.normalizeCode("JMAB23") == "JMAB23")
        // Only one JM prefix is stripped.
        #expect(ListenTogetherConstants.normalizeCode("JMJMAB23") == "JMAB23")
        // Full invite links, web and deep-link forms.
        #expect(ListenTogetherConstants.normalizeCode("https://sangeet.bikram.io/jam/?c=abc-234") == "ABC234")
        #expect(ListenTogetherConstants.normalizeCode("https://grapedjuice.github.io/ytm-rs/jam/?c=abc-234") == "ABC234")
        #expect(ListenTogetherConstants.normalizeCode("sangeet://jam?c=ABC234") == "ABC234")
    }

    @Test
    func normalizeCodeRejectsInvalidCodes() {
        // Wrong prefix (8 characters but not JM), excluded letters (O, 1), and bad lengths.
        #expect(ListenTogetherConstants.normalizeCode("XXAB-C234") == nil)
        #expect(ListenTogetherConstants.normalizeCode("ABC23O") == nil)
        #expect(ListenTogetherConstants.normalizeCode("ABC231") == nil)
        #expect(ListenTogetherConstants.normalizeCode("ABC2345") == nil)
    }

    @Test
    func formatCodeAndShareLink() {
        #expect(ListenTogetherConstants.formatCode("ABC234") == "ABC-234")
        #expect(ListenTogetherConstants.shareLink(for: "ABC234") == "https://sangeet.bikram.io/jam/?c=ABC234")
    }

    // MARK: - ListenTogetherConstants: untrusted-string validation

    @Test
    func isValidVideoIDAcceptsRealIDs() {
        #expect(ListenTogetherConstants.isValidVideoID("dQw4w9WgXcQ"))
        #expect(ListenTogetherConstants.isValidVideoID("abcDEF123_-"))
    }

    @Test
    func isValidVideoIDRejectsPathsAndJunk() {
        #expect(!ListenTogetherConstants.isValidVideoID("../../../../x"))
        #expect(!ListenTogetherConstants.isValidVideoID("dQw4w9WgXcQ/"))
        #expect(!ListenTogetherConstants.isValidVideoID("short"))
        #expect(!ListenTogetherConstants.isValidVideoID(""))
    }

    @Test
    func isValidYouTubeImageURLAcceptsYouTubeHosts() {
        #expect(ListenTogetherConstants.isValidYouTubeImageURL("https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"))
        #expect(ListenTogetherConstants.isValidYouTubeImageURL("https://lh3.googleusercontent.com/abc=w120"))
        #expect(ListenTogetherConstants.isValidYouTubeImageURL("https://yt3.ggpht.com/abc"))
    }

    @Test
    func isValidYouTubeImageURLRejectsEverythingElse() {
        #expect(!ListenTogetherConstants.isValidYouTubeImageURL("file://host/share/a.jpg"))
        #expect(!ListenTogetherConstants.isValidYouTubeImageURL("http://i.ytimg.com/vi/x/a.jpg"))
        #expect(!ListenTogetherConstants.isValidYouTubeImageURL("https://evil.example/a.jpg"))
        #expect(!ListenTogetherConstants.isValidYouTubeImageURL("https://ytimg.com.evil.example/a.jpg"))
        #expect(!ListenTogetherConstants.isValidYouTubeImageURL("https://evilytimg.com/a.jpg"))
        #expect(!ListenTogetherConstants.isValidYouTubeImageURL("https://user@i.ytimg.com/a.jpg"))
        #expect(!ListenTogetherConstants.isValidYouTubeImageURL("https://i.ytimg.com:8080/a.jpg"))
        #expect(!ListenTogetherConstants.isValidYouTubeImageURL("https://127.0.0.1/a.jpg"))
    }

    // MARK: - JamTrack <-> Song

    @Test
    func jamTrackSongRoundTripPreservesFields() throws {
        let thumbnail = try #require(URL(string: "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"))
        let song = self.makeSong(thumbnailURL: thumbnail)

        let roundTripped = JamTrack(song: song).toSong()

        #expect(roundTripped.videoId == "dQw4w9WgXcQ")
        #expect(roundTripped.title == song.title)
        #expect(roundTripped.artistsDisplay == "Rick Astley")
        #expect(roundTripped.duration == 213)
        #expect(roundTripped.thumbnailURL == thumbnail)
    }

    // MARK: - JamRoomState.sanitized()

    @Test
    func sanitizedStateKeepsValidSongsAndStripsUntrustedThumbs() throws {
        // Built directly with a picture from an untrusted host, bypassing the
        // Song conversion (which already declines to carry such a thumbnail).
        let untrusted = JamTrack(
            id: "dQw4w9WgXcQ",
            title: "Never Gonna Give You Up",
            artists: [JamLink(name: "Rick Astley")],
            album: nil,
            duration: 213,
            thumbs: [JamThumb(url: "https://evil.example/a.jpg", width: 60, height: 60)]
        )
        let sanitizedTrack = try #require(untrusted.sanitized())
        #expect(sanitizedTrack.thumbs.isEmpty)

        let trusted = JamTrack(song: self.makeSong())
        let state = self.makeState(queue: [untrusted, trusted], vid: "dQw4w9WgXcQ")

        let sanitized = try #require(state.sanitized())

        // The song stays; only its picture (from a host we would fetch) is dropped.
        #expect(sanitized.queue.count == 2)
        #expect(sanitized.queue[0].id == "dQw4w9WgXcQ")
        #expect(sanitized.queue[0].thumbs.isEmpty)
        #expect(sanitized.queue[0].toSong().thumbnailURL == nil)
        // A YouTube thumbnail survives untouched.
        #expect(sanitized.queue[1].toSong().thumbnailURL != nil)
    }

    @Test
    func sanitizedStateDropsWholeStateOnABadVideoID() {
        // A bad queue entry drops the state: its index counts the queue.
        let badEntry = self.makeState(
            queue: [JamTrack(song: self.makeSong()), JamTrack(song: self.makeSong(videoId: "../x"))],
            vid: "dQw4w9WgXcQ"
        )
        #expect(badEntry.sanitized() == nil)

        // A bad current-video ID drops it too.
        let badVid = self.makeState(queue: [JamTrack(song: self.makeSong())], vid: "../x")
        #expect(badVid.sanitized() == nil)
    }

    // MARK: - JamServerMessage.decode (ytm-rs wire formats)

    @Test
    func decodeWelcome() throws {
        let json = #"{"t":"welcome","you":"member-a","host":"member-a","control":false,"queue":true,"members":[{"id":"member-a","name":"Sam"},{"id":"member-b","name":"Jo"}],"state":\#(self.stateJSON),"tick":{"vid":"dQw4w9WgXcQ","pos":0,"playing":true,"ts":1700000000000},"now":1700000000000}"#
        let message = try self.decode(json)
        #expect(self.messageKind(message) == "welcome")
        #expect(String(describing: message).contains("member-a"))
        #expect(String(describing: message).contains("Sam"))
    }

    @Test
    func decodeMembers() throws {
        let message = try self.decode(#"{"t":"members","host":"a","members":[{"id":"a","name":"Sam"},{"id":"b","name":"Jo"}]}"#)
        #expect(self.messageKind(message) == "members")
        #expect(String(describing: message).contains("Jo"))
    }

    @Test
    func decodeControlDefaultsOmittedQueueToTrue() throws {
        // Older hosts do not send `queue`; guests may still add songs then.
        let omitted = try self.decode(#"{"t":"control","on":true}"#)
        #expect(self.messageKind(omitted) == "control")
        #expect(String(describing: omitted).contains("queue: true"))

        let explicit = try self.decode(#"{"t":"control","on":false,"queue":false}"#)
        #expect(self.messageKind(explicit) == "control")
        #expect(String(describing: explicit).contains("queue: false"))
    }

    @Test
    func decodeStateAndTick() throws {
        let state = try self.decode(#"{"t":"state","queue":[\#(self.trackJSON)],"index":0,"by":{},"owner":{},"entries":[],"vid":"dQw4w9WgXcQ","pos":1200,"playing":true,"ts":1700000000000}"#)
        #expect(self.messageKind(state) == "state")
        #expect(String(describing: state).contains("dQw4w9WgXcQ"))
        #expect(String(describing: state).contains("1200"))

        let tick = try self.decode(#"{"t":"tick","vid":"dQw4w9WgXcQ","pos":1200,"playing":true,"ts":5}"#)
        #expect(self.messageKind(tick) == "tick")
        #expect(String(describing: tick).contains("1200"))
    }

    @Test
    func decodeRequests() throws {
        let seek = try self.decode(#"{"t":"req","from":"a","name":"Sam","cmd":{"k":"seek","pos":3000}}"#)
        #expect(self.messageKind(seek) == "req")
        #expect(String(describing: seek).contains("seek"))
        #expect(String(describing: seek).contains("3000"))

        let toggle = try self.decode(#"{"t":"req","from":"a","name":"Sam","cmd":{"k":"toggle"}}"#)
        #expect(self.messageKind(toggle) == "req")
        #expect(String(describing: toggle).contains("toggle"))

        let add = try self.decode(#"{"t":"req","from":"a","name":"Sam","cmd":{"k":"add","track":\#(self.trackJSON)}}"#)
        #expect(self.messageKind(add) == "req")
        #expect(String(describing: add).contains("Never Gonna Give You Up"))

        let next = try self.decode(#"{"t":"req","from":"a","name":"Sam","cmd":{"k":"next","track":\#(self.trackJSON)}}"#)
        #expect(self.messageKind(next) == "req")
        #expect(String(describing: next).contains("next"))
    }

    @Test
    func decodePongErrorAndEnded() throws {
        let pong = try self.decode(#"{"t":"pong","c":1000,"s":2000}"#)
        #expect(self.messageKind(pong) == "pong")
        #expect(String(describing: pong).contains("1000"))
        #expect(String(describing: pong).contains("2000"))

        let error = try self.decode(#"{"t":"error","code":"denied","msg":"Only the host can control playback"}"#)
        #expect(self.messageKind(error) == "error")
        #expect(String(describing: error).contains("denied"))

        let ended = try self.decode(#"{"t":"ended"}"#)
        #expect(self.messageKind(ended) == "ended")
    }

    @Test
    func decodeRejectsGarbage() {
        #expect(JamServerMessage.decode(from: "not json at all") == nil)
        #expect(JamServerMessage.decode(from: #"{"t":"nope"}"#) == nil)
        #expect(JamServerMessage.decode(from: "") == nil)
    }

    // MARK: - JamClientMessage.encode*

    @Test
    func encodeRequestSeekUsesWireKeys() throws {
        let text = try #require(JamClientMessage.encodeRequest(.seek(pos: 3000)))
        #expect(text.contains("\"k\":\"seek\""))
        #expect(text.contains("\"pos\":3000"))

        let object = try self.parseJSONObject(text)
        #expect(object["t"] as? String == "req")
        let cmd = try #require(object["cmd"] as? [String: Any])
        #expect(cmd["k"] as? String == "seek")
        #expect((cmd["pos"] as? NSNumber)?.intValue == 3000)
    }

    @Test
    func encodeRequestCoversEveryCommandKind() throws {
        let track = JamTrack(song: self.makeSong())

        let addText = try #require(JamClientMessage.encodeRequest(.add(track: track)))
        let add = try self.parseJSONObject(addText)
        #expect((add["cmd"] as? [String: Any])?["k"] as? String == "add")

        let nextText = try #require(JamClientMessage.encodeRequest(.next(track: track)))
        let next = try self.parseJSONObject(nextText)
        #expect((next["cmd"] as? [String: Any])?["k"] as? String == "next")

        let toggle = try #require(JamClientMessage.encodeRequest(.toggle))
        #expect(toggle.contains("\"k\":\"toggle\""))

        let skip = try #require(JamClientMessage.encodeRequest(.skip))
        #expect(skip.contains("\"k\":\"skip\""))

        let prev = try #require(JamClientMessage.encodeRequest(.prev))
        #expect(prev.contains("\"k\":\"prev\""))

        let jump = try #require(JamClientMessage.encodeRequest(.jump(index: 2)))
        #expect(jump.contains("\"k\":\"jump\""))
        #expect(jump.contains("\"index\":2"))
    }

    @Test
    func jamCommandIsControlMatchesTheRelayRule() {
        let track = JamTrack(song: self.makeSong())
        // Adding songs is never playback control; everything else is.
        #expect(!JamCommand.add(track: track).isControl)
        #expect(!JamCommand.next(track: track).isControl)
        #expect(JamCommand.toggle.isControl)
        #expect(JamCommand.skip.isControl)
        #expect(JamCommand.prev.isControl)
        #expect(JamCommand.seek(pos: 0).isControl)
        #expect(JamCommand.jump(index: 0).isControl)
    }

    @Test
    func encodeControlPingEndAndBye() throws {
        let controlText = try #require(JamClientMessage.encodeControl(on: true, queue: false))
        let control = try self.parseJSONObject(controlText)
        #expect(control["t"] as? String == "control")
        #expect(control["on"] as? Bool == true)
        #expect(control["queue"] as? Bool == false)

        let pingText = try #require(JamClientMessage.encodePing(clientMs: 12345))
        let ping = try self.parseJSONObject(pingText)
        #expect(ping["t"] as? String == "ping")
        #expect((ping["c"] as? NSNumber)?.intValue == 12345)

        let end = try self.parseJSONObject(JamClientMessage.encodeEnd())
        #expect(end["t"] as? String == "end")

        let bye = try self.parseJSONObject(JamClientMessage.encodeBye())
        #expect(bye["t"] as? String == "bye")
    }

    @Test
    func encodeStateAndEncodeTickUseWireKeys() throws {
        let state = self.makeState(queue: [JamTrack(song: self.makeSong())], vid: "dQw4w9WgXcQ")
        let stateText = try #require(JamClientMessage.encodeState(state))
        let stateObject = try self.parseJSONObject(stateText)
        #expect(stateObject["t"] as? String == "state")
        #expect(stateObject["vid"] as? String == "dQw4w9WgXcQ")
        #expect((stateObject["pos"] as? NSNumber)?.intValue == 1200)
        #expect(stateObject["playing"] as? Bool == true)
        let queue = try #require(stateObject["queue"] as? [[String: Any]])
        #expect(queue.first?["id"] as? String == "dQw4w9WgXcQ")

        let tick = JamTick(vid: "dQw4w9WgXcQ", pos: 1200, playing: false)
        let tickText = try #require(JamClientMessage.encodeTick(tick))
        let tickObject = try self.parseJSONObject(tickText)
        #expect(tickObject["t"] as? String == "tick")
        #expect(tickObject["vid"] as? String == "dQw4w9WgXcQ")
        #expect((tickObject["pos"] as? NSNumber)?.intValue == 1200)
        #expect(tickObject["playing"] as? Bool == false)
    }

    @Test
    func jamTickPositionAdvancesOnlyWhilePlaying() {
        let receivedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let now = receivedAt.addingTimeInterval(2)

        let playing = JamTick(vid: "dQw4w9WgXcQ", pos: 1200, playing: true)
        #expect(abs(playing.position(since: receivedAt, now: now) - 3.2) < 0.001)

        let paused = JamTick(vid: "dQw4w9WgXcQ", pos: 1200, playing: false)
        #expect(abs(paused.position(since: receivedAt, now: now) - 1.2) < 0.001)
    }

    // MARK: - JamQueueOrder.byListenerOrder

    @Test
    func byListenerOrderInterleavesListenersInTurns() {
        let a: String? = "a"
        let b: String? = "b"
        let c: String? = "c"
        // One song per listener per round, each listener's songs in their own order.
        #expect(JamQueueOrder.byListenerOrder(owners: [a, a, a, b, c, c], listeners: ["a", "b", "c"], after: nil) == [0, 3, 4, 1, 5, 2])
        #expect(JamQueueOrder.byListenerOrder(owners: [a, a, b, a], listeners: ["a", "b"], after: nil) == [0, 2, 1, 3])
    }

    @Test
    func byListenerOrderStartsAfterTheCurrentSongsOwner() {
        let a: String? = "a"
        let b: String? = "b"
        let c: String? = "c"
        #expect(JamQueueOrder.byListenerOrder(owners: [a, b, c], listeners: ["a", "b", "c"], after: "a") == [1, 2, 0])
        // Also when that listener has nothing waiting.
        #expect(JamQueueOrder.byListenerOrder(owners: [a, c], listeners: ["a", "b", "c"], after: "b") == [1, 0])
    }

    @Test
    func byListenerOrderKeepsUnownedSongsLastInTheirOrder() {
        let a: String? = "a"
        let b: String? = "b"
        // Playlist / autoplay songs (no owner) go after everyone's, as they were.
        #expect(JamQueueOrder.byListenerOrder(owners: [nil, a, nil, a, b, nil], listeners: ["a", "b"], after: nil) == [1, 4, 3, 0, 2, 5])
        #expect(JamQueueOrder.byListenerOrder(owners: [nil, nil], listeners: ["a"], after: nil) == [0, 1])
        let empty: [String?] = []
        #expect(JamQueueOrder.byListenerOrder(owners: empty, listeners: ["a"], after: nil) == [])
    }

    @Test
    func byListenerOrderKeepsDepartedListenersTurnsAfterThosePresent() {
        let a: String? = "a"
        let b: String? = "b"
        let gone: String? = "gone"
        #expect(JamQueueOrder.byListenerOrder(owners: [gone, gone, a, b], listeners: ["a", "b"], after: nil) == [2, 3, 0, 1])
    }

    @Test
    func queueOrderDisplayNamesAreDistinct() {
        #expect(!JamQueueOrder.added.displayName.isEmpty)
        #expect(!JamQueueOrder.byListener.displayName.isEmpty)
        #expect(JamQueueOrder.added.displayName != JamQueueOrder.byListener.displayName)
    }
}
