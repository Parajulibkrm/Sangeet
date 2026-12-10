import Foundation
import Testing

@testable import Sangeet

@Suite(.serialized)
@MainActor
struct Stage5ExtrasTests {
    // MARK: - DiscordIPCFraming

    private func parseJSONObject(_ data: Data) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: data)
        return try #require(object as? [String: Any])
    }

    @Test
    func discordFramingEncodeDecodeHeaderRoundTrip() {
        let payload = Data(#"{"hello":"world"}"#.utf8)
        let framed = DiscordIPCFraming.encode(opcode: 0, payload: payload)

        #expect(framed.count == 8 + payload.count)
        // Exact little-endian opcode (0) then little-endian byte length.
        #expect(Array(framed.prefix(4)) == [0, 0, 0, 0])
        let lengthBytes = Array(framed.dropFirst(4).prefix(4))
        let expectedLength = UInt32(payload.count)
        #expect(lengthBytes == [
            UInt8(expectedLength & 0xFF),
            UInt8((expectedLength >> 8) & 0xFF),
            UInt8((expectedLength >> 16) & 0xFF),
            UInt8((expectedLength >> 24) & 0xFF),
        ])
        #expect(Array(framed.suffix(payload.count)) == Array(payload))

        let decoded = DiscordIPCFraming.decodeHeader(framed)
        #expect(decoded?.opcode == 0)
        #expect(decoded?.length == UInt32(payload.count))
    }

    @Test
    func discordFramingDecodeHeaderRejectsShortData() {
        #expect(DiscordIPCFraming.decodeHeader(Data([1, 2, 3])) == nil)
        #expect(DiscordIPCFraming.decodeHeader(Data()) == nil)
    }

    @Test
    func discordActivityPayloadContainsSetActivityFields() throws {
        let artworkURL = try #require(URL(string: "https://example.com/artwork.jpg"))
        let data = try #require(
            DiscordIPCFraming.buildActivityPayload(
                pid: 4242,
                title: "Never Gonna Give You Up",
                artist: "Rick Astley",
                album: "Whenever You Need Somebody",
                artworkURL: artworkURL,
                duration: 213,
                progress: 12,
                isPlaying: true,
                videoId: "dQw4w9WgXcQ"
            )
        )
        let object = try self.parseJSONObject(data)
        #expect(object["cmd"] as? String == "SET_ACTIVITY")

        let args = try #require(object["args"] as? [String: Any])
        #expect((args["pid"] as? NSNumber)?.intValue == 4242)

        let activity = try #require(args["activity"] as? [String: Any])
        #expect((activity["type"] as? NSNumber)?.intValue == 2)
        #expect(activity["details"] as? String == "Never Gonna Give You Up")
        #expect(activity["state"] as? String == "Rick Astley")

        let timestamps = try #require(activity["timestamps"] as? [String: Any])
        let start = try #require((timestamps["start"] as? NSNumber)?.int64Value)
        let end = try #require((timestamps["end"] as? NSNumber)?.int64Value)
        #expect(end - start == 213)
        #expect(start > 0)

        let assets = try #require(activity["assets"] as? [String: Any])
        #expect(assets["large_image"] as? String == artworkURL.absoluteString)
        #expect(assets["large_text"] as? String == "Whenever You Need Somebody")
    }

    @Test
    func discordClearPayloadSetsActivityToNull() throws {
        let data = try #require(DiscordIPCFraming.buildClearPayload(pid: 4242))
        let object = try self.parseJSONObject(data)
        #expect(object["cmd"] as? String == "SET_ACTIVITY")

        let args = try #require(object["args"] as? [String: Any])
        #expect((args["pid"] as? NSNumber)?.intValue == 4242)
        #expect(args["activity"] is NSNull)
    }

    // MARK: - AudioSpectrumState

    @Test
    func audioSpectrumIsObservedTracksBalance() {
        let spectrum = AudioSpectrumState.shared
        spectrum.reset()
        spectrum.endObserving()
        #expect(!spectrum.isObserved)

        spectrum.beginObserving()
        #expect(spectrum.isObserved)

        spectrum.beginObserving()
        spectrum.endObserving()
        #expect(spectrum.isObserved)

        spectrum.endObserving()
        #expect(!spectrum.isObserved)

        // Extra endObserving calls do not go negative.
        spectrum.endObserving()
        #expect(!spectrum.isObserved)
    }

    @Test
    func audioSpectrumReadBandsReturnsSixteenZerosWhenUnobserved() {
        let spectrum = AudioSpectrumState.shared
        spectrum.reset()
        spectrum.endObserving()
        #expect(!spectrum.isObserved)

        spectrum.publish([Float](repeating: 1, count: 16))
        let bands = spectrum.readBands()
        #expect(bands.count == 16)
        #expect(bands == [Float](repeating: 0, count: 16))
    }

    @Test
    func audioSpectrumPublishClampsAndStoresWhenObserved() {
        let spectrum = AudioSpectrumState.shared
        spectrum.reset()
        spectrum.endObserving()
        spectrum.beginObserving()
        defer { spectrum.endObserving() }

        var input = [Float](repeating: 0.5, count: 16)
        input[0] = 2.0
        input[1] = -1.0
        input[2] = 0.25
        spectrum.publish(input)

        let bands = spectrum.readBands()
        #expect(bands.count == 16)
        #expect(bands.allSatisfy { $0 >= 0 && $0 <= 1 })
        #expect(bands[0] > 0)
        #expect(bands[1] == 0)
        #expect(bands[2] > 0)
    }

    @Test
    func audioSpectrumResetZerosBands() {
        let spectrum = AudioSpectrumState.shared
        spectrum.reset()
        spectrum.endObserving()
        spectrum.beginObserving()
        defer { spectrum.endObserving() }

        spectrum.publish([Float](repeating: 1, count: 16))
        spectrum.reset()

        let bands = spectrum.readBands()
        #expect(bands.count == 16)
        #expect(bands.allSatisfy { $0 == 0 })
    }

    // MARK: - AudioDSPState fade gain

    @Test
    func audioDSPSetFadeGainClampsAndUpdatesSnapshot() {
        let dsp = AudioDSPState.shared
        defer { dsp.setFadeGain(1) }

        dsp.setFadeGain(0.5)
        #expect(dsp.snapshot()?.fadeGain == 0.5)

        dsp.setFadeGain(1.4)
        #expect(dsp.snapshot()?.fadeGain == 1)

        dsp.setFadeGain(-0.25)
        #expect(dsp.snapshot()?.fadeGain == 0)

        dsp.setFadeGain(0.75)
        #expect(dsp.snapshot()?.fadeGain == 0.75)
    }

    // MARK: - GlobalHotkeyAction

    @Test
    func globalHotkeyActionsHaveUniqueIDsAndShortcutLabels() {
        let actions = GlobalHotkeyAction.allCases
        #expect(actions.count == 5)
        #expect(Set(actions.map(\.rawValue)).count == actions.count)
        #expect(actions.allSatisfy { !$0.displayShortcut.isEmpty })
        #expect(Set(actions.map(\.displayShortcut)).count == actions.count)
    }

    // MARK: - SettingsManager Stage 5 defaults

    @Test
    func settingsManagerStage5Defaults() throws {
        let suiteName = "Stage5ExtrasTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsManager(defaults: defaults)
        #expect(settings.discordRPCEnabled == false)
        #expect(settings.globalHotkeysEnabled == false)
        #expect(settings.musicPlaybackRate == 1.0)
        #expect(settings.crossfadeDuration == 0.0)
        #expect(settings.showAudioSpectrum == true)
    }
}
