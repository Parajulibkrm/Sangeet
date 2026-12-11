import AVFoundation
import CoreAudio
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

    // MARK: - VoiceSearchService

    @Test
    func voiceSearchNormalizedRMSLevelIsZeroForEmptyAndSilentBuffers() {
        let emptyBuffer = VoiceSearchService.normalizedRMSLevel(
            samples: UnsafeBufferPointer<Float>(start: nil, count: 0)
        )
        #expect(emptyBuffer == 0)

        let silent: [Float] = [Float](repeating: 0, count: 16)
        let silentLevel = silent.withUnsafeBufferPointer {
            VoiceSearchService.normalizedRMSLevel(samples: $0)
        }
        #expect(silentLevel == 0)
    }

    @Test
    func voiceSearchNormalizedRMSLevelIsPositiveAndClamped() {
        let constant: [Float] = [Float](repeating: 0.1, count: 16)
        let level = constant.withUnsafeBufferPointer {
            VoiceSearchService.normalizedRMSLevel(samples: $0)
        }
        #expect(level > 0)
        #expect(level <= 1)

        let sineWave = (0..<16).map { sin(Float($0) / 16 * 2 * .pi) * 0.5 }
        let sineLevel = sineWave.withUnsafeBufferPointer {
            VoiceSearchService.normalizedRMSLevel(samples: $0)
        }
        #expect(sineLevel > 0)
        #expect(sineLevel <= 1)

        let loud: [Float] = [Float](repeating: 1, count: 16)
        let loudLevel = loud.withUnsafeBufferPointer {
            VoiceSearchService.normalizedRMSLevel(samples: $0)
        }
        #expect(loudLevel <= 1)
        #expect(loudLevel == 1)
    }

    @Test
    func voiceSearchNormalizedRMSLevelFromAudioBuffer() throws {
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16))
        buffer.frameLength = 16
        let channel = try #require(buffer.floatChannelData)[0]
        for index in 0..<16 {
            channel[index] = 0
        }
        #expect(VoiceSearchService.normalizedRMSLevel(from: buffer) == 0)

        for index in 0..<16 {
            channel[index] = 0.1
        }
        let level = VoiceSearchService.normalizedRMSLevel(from: buffer)
        #expect(level > 0)
        #expect(level <= 1)
    }

    @Test
    func voiceSearchCleanedTranscriptTrimsAndCollapsesWhitespace() {
        #expect(VoiceSearchService.cleanedTranscript("  hello   world  ") == "hello world")
        #expect(VoiceSearchService.cleanedTranscript("\n hello \n\t world \n again \n") == "hello world again")
        #expect(VoiceSearchService.cleanedTranscript("already clean") == "already clean")
        #expect(VoiceSearchService.cleanedTranscript("") == "")
        #expect(VoiceSearchService.cleanedTranscript("   \n\t  ") == "")
    }

    @Test
    func voiceSearchServiceStartsIdleAndStopReturnsToIdle() {
        let service = VoiceSearchService()
        #expect(service.state == .idle)
        #expect(service.inputLevel == 0)

        service.stop()
        #expect(service.state == .idle)
        #expect(service.inputLevel == 0)
    }

    // MARK: - AcousticFingerprinter

    private func littleEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
        let bytes = [UInt8](data)
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    @Test
    func acousticSignaturePulsedToneProducesBandOnePeaksAndValidBinary() {
        var samples = [Float]()
        samples.reserveCapacity(48_000)
        for index in 0..<48_000 {
            let t = Float(index) / 16_000
            let segment = index / 4_000
            if segment % 2 == 0 {
                samples.append(0.5 * sin(2 * Float.pi * 1000 * t))
            } else {
                samples.append(0)
            }
        }

        let signature = AcousticSignature.fromSamples(samples)

        #expect(signature.peakCount > 0)
        #expect(!signature.bands[1].isEmpty)
        #expect(signature.durationMs == 3000)

        let binary = signature.toBinary()
        #expect(binary.count >= 56)
        #expect(self.littleEndianUInt32(binary, at: 0) == 0xcafe2580)
        let expectedLength = UInt32(binary.count - 48)
        #expect(self.littleEndianUInt32(binary, at: 8) == expectedLength)
        #expect(self.littleEndianUInt32(binary, at: 52) == expectedLength)
        #expect(AcousticSignature.ieeeCRC32(binary[8...]) == self.littleEndianUInt32(binary, at: 4))
        #expect(signature.toURI().hasPrefix("data:audio/vnd.shazam.sig;base64,"))
    }

    @Test
    func acousticIEEEcrc32MatchesStandardCheckVector() {
        #expect(AcousticSignature.ieeeCRC32(Data("123456789".utf8)) == 0xCBF43926)
    }

    @Test
    func monoResamplerDownsamples48kTo16kPreservingTone() {
        var samples = [Float]()
        samples.reserveCapacity(48_000)
        for index in 0..<48_000 {
            let t = Double(index) / 48_000.0
            samples.append(0.5 * Float(sin(2 * Double.pi * 1000 * t)))
        }

        var resampler = MonoResampler16k()
        let output = resampler.append(monoSamples: samples, inputSampleRate: 48_000)

        #expect(abs(output.count - 16_000) <= 2)
        #expect(output.allSatisfy { $0.isFinite })

        let sumOfSquares = output.reduce(Float(0)) { $0 + $1 * $1 }
        let rms = (sumOfSquares / Float(output.count)).squareRoot()
        #expect(rms > 0.25)

        var crossings = 0
        if output.count > 1 {
            for index in 1..<output.count where (output[index - 1] < 0) != (output[index] < 0) {
                crossings += 1
            }
        }
        #expect(crossings >= 1800 && crossings <= 2200)
    }

    // MARK: - ShazamDiscoveryClient parsing

    @Test
    func shazamDiscoveryParseReturnsTrackWhenPresent() {
        let data = Data(#"{"matches":[{}],"track":{"title":"Glue Song","subtitle":"beabadoobee"}}"#.utf8)
        #expect(
            ShazamDiscoveryClient.parseDiscoveryResponse(data)
                == RecognizedTrack(title: "Glue Song", artist: "beabadoobee")
        )
    }

    @Test
    func shazamDiscoveryParseReturnsNilWhenNoTrack() {
        let data = Data(#"{"matches":[],"retryms":6000}"#.utf8)
        #expect(ShazamDiscoveryClient.parseDiscoveryResponse(data) == nil)
    }

    // MARK: - AudDRecognitionClient

    private func littleEndianUInt16(_ data: Data, at offset: Int) -> UInt16 {
        let bytes = [UInt8](data)
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private func littleEndianInt16(_ data: Data, at offset: Int) -> Int16 {
        Int16(bitPattern: self.littleEndianUInt16(data, at: offset))
    }

    @Test
    func audDEncodePCM16WAVProducesValidRIFFHeaderAndSamples() {
        let samples: [Float] = [0, 0.5, -0.5, 1, -1, 0.25]
        let data = AudDRecognitionClient.encodePCM16WAV(samples: samples)

        #expect(data.count == 44 + samples.count * 2)
        let bytes = [UInt8](data)
        #expect(String(decoding: bytes[0..<4], as: UTF8.self) == "RIFF")
        #expect(self.littleEndianUInt32(data, at: 4) == UInt32(36 + samples.count * 2))
        #expect(String(decoding: bytes[8..<12], as: UTF8.self) == "WAVE")
        #expect(String(decoding: bytes[12..<16], as: UTF8.self) == "fmt ")
        #expect(self.littleEndianUInt32(data, at: 16) == 16)
        #expect(self.littleEndianUInt16(data, at: 20) == 1)
        #expect(self.littleEndianUInt16(data, at: 22) == 1)
        #expect(self.littleEndianUInt32(data, at: 24) == 16_000)
        #expect(self.littleEndianUInt32(data, at: 28) == 32_000)
        #expect(self.littleEndianUInt16(data, at: 32) == 2)
        #expect(self.littleEndianUInt16(data, at: 34) == 16)
        #expect(String(decoding: bytes[36..<40], as: UTF8.self) == "data")
        #expect(self.littleEndianUInt32(data, at: 40) == UInt32(samples.count * 2))

        #expect(self.littleEndianInt16(data, at: 44) == 0)
        #expect(self.littleEndianInt16(data, at: 46) == 16_383)
        #expect(self.littleEndianInt16(data, at: 48) == -16_383)
        #expect(self.littleEndianInt16(data, at: 50) == 32_767)
        #expect(self.littleEndianInt16(data, at: 52) == -32_767)
        #expect(self.littleEndianInt16(data, at: 54) == 8191)
    }

    @Test
    func audDNormalizeForRecognitionAmplifiesQuietSignals() {
        let quiet = AudDRecognitionClient.normalizeForRecognition([0.02, -0.01, 0])
        #expect(abs(quiet[0] - 0.48) < 0.001)
        #expect(abs(abs(quiet[1]) - 0.24) < 0.001)
        #expect(quiet[2] == 0)

        let moderate = AudDRecognitionClient.normalizeForRecognition([0.1, -0.05])
        #expect(abs(moderate[0] - 0.75) < 0.001)
        #expect(abs(abs(moderate[1]) - 0.375) < 0.001)
    }

    @Test
    func audDNormalizeForRecognitionLeavesSilentSignalsUntouched() {
        let silent: [Float] = [0.0005, -0.0005, 0]
        #expect(AudDRecognitionClient.normalizeForRecognition(silent) == silent)
    }

    @Test
    func audDNormalizeForRecognitionNeverExceedsUnitRange() {
        let amplified = AudDRecognitionClient.normalizeForRecognition([0.05, -0.04, 0.03])
        #expect(amplified.allSatisfy { $0 >= -1 && $0 <= 1 })

        let loud: [Float] = [0.8, -0.9]
        #expect(AudDRecognitionClient.normalizeForRecognition(loud) == loud)
    }

    @Test
    func audDParseResponseReturnsTrackWhenPresent() {
        let data = Data(#"{"status":"success","result":{"artist":"Sujan Chapagain","title":"Mathi Mathi Pantharai ma"}}"#.utf8)
        #expect(
            AudDRecognitionClient.parseResponse(data)
                == RecognizedTrack(title: "Mathi Mathi Pantharai ma", artist: "Sujan Chapagain")
        )
    }

    @Test
    func audDParseResponseReturnsNilForNullResultAndErrorStatus() {
        #expect(AudDRecognitionClient.parseResponse(Data(#"{"status":"success","result":null}"#.utf8)) == nil)
        #expect(AudDRecognitionClient.parseResponse(Data(#"{"status":"error"}"#.utf8)) == nil)
    }

    @Test
    func settingsManagerAudDAPITokenDefaultsToEmpty() throws {
        let suiteName = "Stage5ExtrasTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsManager(defaults: defaults)
        #expect(settings.auddAPIToken == "")
    }

    // MARK: - ShazamKit Tier 1 signature

    @Test
    func shazamKitSignatureFrom16kSamplesProducesValidSignatureAndNilForEmpty() throws {
        var samples = [Float]()
        samples.reserveCapacity(16_000 * 3)
        for index in 0..<(16_000 * 3) {
            let t = Float(index) / 16_000
            samples.append(0.5 * sin(2 * Float.pi * 440 * t))
        }

        let signature = try #require(SongRecognitionService.makeShazamKitSignature(fromSamples16k: samples))
        #expect(signature.duration > 2.5)
        #expect(!signature.dataRepresentation.isEmpty)
        #expect(SongRecognitionService.makeShazamKitSignature(fromSamples16k: []) == nil)
    }

    // MARK: - SongRecognitionHistory

    private func tempHistoryFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SangeetTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("recognized-songs.json")
    }

    @Test
    func songRecognitionHistoryRecordsAndReloadsFromTempFile() throws {
        let fileURL = self.tempHistoryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let recognizedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let history = SongRecognitionHistory(fileURL: fileURL)
        history.record(title: "  Glue Song  ", artist: " beabadoobee ", song: .placeholder(videoId: "abc123"), at: recognizedAt)

        #expect(history.entries.count == 1)
        #expect(history.entries.first?.title == "Glue Song")
        #expect(history.entries.first?.artist == "beabadoobee")
        #expect(history.entries.first?.videoId == "abc123")
        #expect(history.entries.first?.recognizedAt == recognizedAt)

        let reloaded = SongRecognitionHistory(fileURL: fileURL)
        #expect(reloaded.entries == history.entries)
    }

    @Test
    func songRecognitionHistoryDeduplicatesWithinFiveMinutes() {
        let fileURL = self.tempHistoryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let firstDate = Date(timeIntervalSince1970: 1_700_000_000)
        let secondDate = firstDate.addingTimeInterval(60)
        let history = SongRecognitionHistory(fileURL: fileURL)
        history.record(title: "Glue Song", artist: "beabadoobee", song: .placeholder(videoId: "abc123"), at: firstDate)
        history.record(title: "glue song", artist: "BEABADOOBEE", song: nil, at: secondDate)

        #expect(history.entries.count == 1)
        #expect(history.entries.first?.recognizedAt == secondDate)
        #expect(history.entries.first?.videoId == "abc123")
    }

    @Test
    func songRecognitionHistoryRemoveAndClearAll() {
        let fileURL = self.tempHistoryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let history = SongRecognitionHistory(fileURL: fileURL)
        history.record(title: "One", artist: "Artist One", song: nil, at: Date(timeIntervalSince1970: 1_700_000_000))
        history.record(title: "Two", artist: "Artist Two", song: nil, at: Date(timeIntervalSince1970: 1_700_000_600))
        #expect(history.entries.count == 2)

        if let first = history.entries.first {
            history.remove(id: first.id)
        }
        #expect(history.entries.count == 1)
        #expect(history.entries.first?.title == "One")

        history.clearAll()
        #expect(history.entries.isEmpty)
        #expect(SongRecognitionHistory(fileURL: fileURL).entries.isEmpty)
    }

    // MARK: - URLHandler identify / voice search

    @Test
    func urlHandlerParsesIdentifySongDeepLinks() throws {
        #expect(URLHandler.parse(try #require(URL(string: "sangeet://identify"))) == .identifySong(autoPlay: false, source: nil, showUI: false))
        #expect(URLHandler.parse(try #require(URL(string: "sangeet://shazam"))) == .identifySong(autoPlay: false, source: nil, showUI: false))
        #expect(URLHandler.parse(try #require(URL(string: "sangeet://listen"))) == .identifySong(autoPlay: false, source: nil, showUI: false))
        #expect(URLHandler.parse(try #require(URL(string: "sangeet://identify?autoplay=1&source=mac"))) == .identifySong(autoPlay: true, source: "mac", showUI: false))
        #expect(URLHandler.parse(try #require(URL(string: "sangeet://identify-play?source=mic"))) == .identifySong(autoPlay: true, source: "mic", showUI: false))
        #expect(URLHandler.parse(try #require(URL(string: "sangeet://identify?ui=1"))) == .identifySong(autoPlay: false, source: nil, showUI: true))
    }

    @Test
    func audioOutputMonitorPausesOnlyOnHeadphoneDisconnect() {
        let bt = UInt32(kAudioDeviceTransportTypeBluetooth)
        let builtIn = UInt32(kAudioDeviceTransportTypeBuiltIn)
        let usb = UInt32(kAudioDeviceTransportTypeUSB)
        // BT / USB -> built-in speakers: pause!
        #expect(AudioOutputMonitor.shouldPauseOnRouteChange(previousTransport: bt, previousWasWiredHeadphones: false, newTransport: builtIn, newIsWiredHeadphones: false))
        #expect(AudioOutputMonitor.shouldPauseOnRouteChange(previousTransport: usb, previousWasWiredHeadphones: false, newTransport: builtIn, newIsWiredHeadphones: false))
        // Wired headphones unplugged -> built-in speakers: pause!
        #expect(AudioOutputMonitor.shouldPauseOnRouteChange(previousTransport: builtIn, previousWasWiredHeadphones: true, newTransport: builtIn, newIsWiredHeadphones: false))
        // Plugging headphones IN or switching BT -> USB: do NOT pause!
        #expect(!AudioOutputMonitor.shouldPauseOnRouteChange(previousTransport: builtIn, previousWasWiredHeadphones: false, newTransport: bt, newIsWiredHeadphones: false))
        #expect(!AudioOutputMonitor.shouldPauseOnRouteChange(previousTransport: bt, previousWasWiredHeadphones: false, newTransport: usb, newIsWiredHeadphones: false))
    }

    @Test
    func discordRPCPrefsHideDetailsAndCustomNameWork() throws {
        var prefs = DiscordRPCPrefs.default
        prefs.hideDetails = true
        prefs.appName = "My Music"
        let hiddenData = DiscordIPCFraming.activityPayload(
            title: "Secret Song",
            artist: "Secret Artist",
            album: "Secret Album",
            artworkURL: URL(string: "https://example.com/art.jpg"),
            videoId: "abc123",
            elapsedSeconds: 30,
            durationSeconds: 180,
            isPlaying: true,
            pid: 42,
            prefs: prefs
        )
        let json = try #require(JSONSerialization.jsonObject(with: hiddenData) as? [String: Any])
        let args = try #require(json["args"] as? [String: Any])
        let activity = try #require(args["activity"] as? [String: Any])
        #expect(activity["name"] as? String == "My Music")
        #expect(activity["details"] == nil)
        #expect(activity["assets"] == nil)
        #expect(activity["buttons"] == nil)
    }

    @Test
    func urlHandlerParsesVoiceSearchDeepLinks() throws {
        #expect(URLHandler.parse(try #require(URL(string: "sangeet://voice-search"))) == .voiceSearch)
        #expect(URLHandler.parse(try #require(URL(string: "sangeet://voice"))) == .voiceSearch)
    }

    @Test
    func urlHandlerParsesSearchDeepLinks() throws {
        #expect(URLHandler.parse(try #require(URL(string: "sangeet://search?q=lofi%20beats"))) == .searchMusic(query: "lofi beats"))
        #expect(URLHandler.parse(try #require(URL(string: "sangeet://search"))) == .searchMusic(query: ""))
        #expect(URLHandler.parse(try #require(URL(string: "sangeet://search-youtube?q=swift%206"))) == .searchYouTube(query: "swift 6"))
        #expect(URLHandler.parse(try #require(URL(string: "sangeet://search-youtube"))) == .searchYouTube(query: ""))
    }

    // MARK: - UpdateCheckService

    @Test
    func updateCheckIsVersionNewerThanComparesNumericComponents() {
        #expect(UpdateCheckService.isVersion("0.6.0", newerThan: "0.5.0"))
        #expect(UpdateCheckService.isVersion("v1.0.0", newerThan: "0.9.9"))
        #expect(UpdateCheckService.isVersion("0.5.1", newerThan: "0.5.0"))
        #expect(UpdateCheckService.isVersion("0.10.0", newerThan: "0.9.0"))
    }

    @Test
    func updateCheckIsVersionNewerThanRejectsEqualAndOlderVersions() {
        #expect(!UpdateCheckService.isVersion("0.5.0", newerThan: "0.5.0"))
        #expect(!UpdateCheckService.isVersion("0.4.9", newerThan: "0.5.0"))
    }

    @Test
    func updateCheckReadsReleaseFromLatestRedirect() throws {
        let page = try #require(URL(string: "https://github.com/o/r/releases/tag/v0.5.1"))
        let info = try #require(UpdateCheckService.releaseFromTagPageURL(page, repository: "o/r"))
        #expect(info.version == "0.5.1")
        #expect(info.dmgDownloadURL?.absoluteString == "https://github.com/o/r/releases/download/v0.5.1/Sangeet-0.5.1.dmg")
        let noRelease = try #require(URL(string: "https://github.com/o/r/releases"))
        #expect(UpdateCheckService.releaseFromTagPageURL(noRelease, repository: "o/r") == nil)
    }

    @Test
    func updateCheckExplainsGitHubRateLimit() throws {
        let url = try #require(URL(string: "https://api.github.com/repos/o/r/releases/latest"))
        let limited = try #require(HTTPURLResponse(
            url: url, statusCode: 403, httpVersion: nil,
            headerFields: ["x-ratelimit-remaining": "0", "x-ratelimit-reset": "1796967145"]
        ))
        #expect(UpdateCheckService.failureMessage(for: limited).hasPrefix("GitHub's update-check limit was reached. Try again after "))
        let forbidden = try #require(HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: [:]))
        #expect(UpdateCheckService.failureMessage(for: forbidden) == "Could not check for updates (HTTP 403).")
    }

    @Test
    func updateCheckParseReleaseParsesLatestReleaseJSON() throws {
        let json = """
        {
          "tag_name": "v0.6.0",
          "name": "Sangeet 0.6.0",
          "body": "New features and fixes.",
          "html_url": "https://github.com/Parajulibkrm/Sangeet/releases/tag/v0.6.0",
          "assets": [
            {
              "name": "Sangeet.zip",
              "browser_download_url": "https://github.com/Parajulibkrm/Sangeet/releases/download/v0.6.0/Sangeet.zip"
            },
            {
              "name": "Sangeet.dmg",
              "browser_download_url": "https://github.com/Parajulibkrm/Sangeet/releases/download/v0.6.0/Sangeet.dmg"
            }
          ]
        }
        """
        let info = try #require(UpdateCheckService.parseRelease(Data(json.utf8)))
        #expect(info.version == "0.6.0")
        #expect(info.tagName == "v0.6.0")
        #expect(info.title == "Sangeet 0.6.0")
        #expect(info.notes == "New features and fixes.")
        #expect(info.releasePageURL.absoluteString == "https://github.com/Parajulibkrm/Sangeet/releases/tag/v0.6.0")
        #expect(info.dmgDownloadURL?.absoluteString == "https://github.com/Parajulibkrm/Sangeet/releases/download/v0.6.0/Sangeet.dmg")
    }

    @Test
    func settingsManagerShowRecognitionMenuBarDefaultsToTrue() throws {
        let suiteName = "Stage5ExtrasTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsManager(defaults: defaults)
        #expect(settings.showRecognitionMenuBar == true)
    }
}
