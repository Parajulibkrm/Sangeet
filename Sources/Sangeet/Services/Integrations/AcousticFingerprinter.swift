import Accelerate
import AVFoundation
import Foundation

struct AcousticSignature: Sendable {
    static let sampleRate: UInt32 = 16_000

    struct Peak: Sendable {
        let fftPass: UInt32
        let magnitude: UInt16
        let bin: UInt16
    }

    let sampleCount: UInt32
    let bands: [[Peak]]

    var durationMs: UInt32 {
        UInt32((UInt64(self.sampleCount) * 1000) / UInt64(Self.sampleRate))
    }

    var peakCount: Int {
        self.bands.reduce(0) { $0 + $1.count }
    }

    // MARK: - Fingerprinting

    static func fromSamples(_ samples: [Float]) -> AcousticSignature {
        var bands: [[Peak]] = [[], [], [], []]
        let sampleCount = UInt32(clamping: samples.count)

        guard let fftSetup = vDSP_create_fftsetup(11, FFTRadix(kFFTRadix2)) else {
            return AcousticSignature(sampleCount: sampleCount, bands: bands)
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        // 2048-point Hanning window (2050-point window without its zero endpoints).
        let window: [Float] = (0..<2048).map { index in
            Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(index + 1) / 2049.0))
        }

        var ring = [Int16](repeating: 0, count: 2048)
        var ringAt = 0

        var ffts = [[Float]](repeating: [Float](repeating: 0, count: 1025), count: 256)
        var spread = [[Float]](repeating: [Float](repeating: 0, count: 1025), count: 256)
        var fftsAt: UInt8 = 0
        var spreadAt: UInt8 = 0
        var spreadDone: UInt32 = 0

        func magnitude(_ value: Float) -> Float {
            max(logf(value), 1.0 / 64.0) * 1477.3 + 6144.0
        }

        var chunkStart = 0
        while chunkStart < samples.count {
            // Feed one 128-sample chunk into the Int16 ring buffer.
            for offset in 0..<128 {
                let index = chunkStart + offset
                let sample: Float = index < samples.count ? samples[index] : 0
                let value: Int16 = sample.isFinite
                    ? Int16(clamping: Int(sample * 32768.0))
                    : 0
                ring[(ringAt + offset) & 2047] = value
            }
            ringAt = (ringAt + 128) & 2047
            chunkStart += 128

            // Window the last 2048 samples in chronological order.
            var fftIn = [Float](repeating: 0, count: 2048)
            for index in 0..<2048 {
                fftIn[index] = Float(ring[(index + ringAt) & 2047]) * window[index]
            }

            // Pack into split-complex form and run the real FFT.
            var realp = [Float](repeating: 0, count: 1024)
            var imagp = [Float](repeating: 0, count: 1024)
            for index in 0..<1024 {
                realp[index] = fftIn[2 * index]
                imagp[index] = fftIn[2 * index + 1]
            }
            // vDSP_fft_zrip outputs 2x the standard DFT, so dividing by
            // 4 * 2^17 yields the exact power spectrum (|X[k]|^2) / 2^17.
            let scale = 1.0 / Float(1 << 19)
            var spectrum = [Float](repeating: 0, count: 1025)
            realp.withUnsafeMutableBufferPointer { realBuffer in
                imagp.withUnsafeMutableBufferPointer { imagBuffer in
                    guard let realBase = realBuffer.baseAddress,
                          let imagBase = imagBuffer.baseAddress
                    else { return }
                    var splitComplex = DSPSplitComplex(realp: realBase, imagp: imagBase)
                    vDSP_fft_zrip(
                        fftSetup,
                        &splitComplex,
                        1,
                        11,
                        FFTDirection(kFFTDirection_Forward)
                    )
                    spectrum[0] = max((realBase[0] * realBase[0]) * scale, 1e-10)
                    spectrum[1024] = max((imagBase[0] * imagBase[0]) * scale, 1e-10)
                    for bin in 1..<1024 {
                        spectrum[bin] = max(
                            (realBase[bin] * realBase[bin] + imagBase[bin] * imagBase[bin]) * scale,
                            1e-10
                        )
                    }
                }
            }

            ffts[Int(fftsAt)] = spectrum
            fftsAt &+= 1

            // Peak spreading: frequency direction on the latest spectrum.
            var latest = spectrum
            for index in 0...1022 {
                latest[index] = max(latest[index], latest[index + 1], latest[index + 2])
            }
            spread[Int(spreadAt)] = latest

            // Peak spreading: time direction into spectra 1, 3 and 6 passes ago.
            for former in [1, 3, 6] {
                let target = Int(spreadAt &- UInt8(former))
                for index in 0..<1025 {
                    spread[target][index] = max(spread[target][index], latest[index])
                }
            }

            spreadAt &+= 1
            spreadDone += 1

            // Peak recognition.
            guard spreadDone >= 46 else { continue }
            let fft46 = ffts[Int(fftsAt &- 46)]
            let spread49 = spread[Int(spreadAt &- 49)]

            for bin in 10...1014 {
                let value = fft46[bin]
                guard value >= (1.0 / 64.0), value >= spread49[bin - 1] else { continue }

                // Frequency local maximum.
                var around = Float(0)
                for offset in [-10, -7, -4, -3, 1, 2, 5, 8] {
                    around = max(around, spread49[bin + offset])
                }
                guard value > around else { continue }

                // Time local maximum.
                around = 0
                for offset in [-53, -45, 165, 172, 179, 186, 193, 200, 214, 221, 228, 235, 242, 249] {
                    around = max(around, spread[(Int(spreadAt) + offset) & 255][bin - 1])
                }
                guard value > around else { continue }

                // Parabolic interpolation of the peak bin.
                let m = magnitude(value)
                let before = magnitude(fft46[bin - 1])
                let after = magnitude(fft46[bin + 1])
                let variation1 = m * 2.0 - before - after
                guard variation1 > 0, variation1.isFinite else { continue }
                let variation2 = (after - before) * 32.0 / variation1
                let correctedInt = bin * 64 + Int(variation2)
                guard correctedInt >= 0, correctedInt <= Int(UInt16.max) else { continue }
                let corrected = UInt16(correctedInt)
                let hz = Int(Float(corrected) * (16000.0 / 2.0 / 1024.0 / 64.0))

                let band: Int
                switch hz {
                case 250...519: band = 0
                case 520...1449: band = 1
                case 1450...3499: band = 2
                case 3500...5500: band = 3
                default: continue
                }

                let clampedMag = UInt16(clamping: Int(max(0, min(m, Float(UInt16.max)))))
                bands[band].append(
                    Peak(fftPass: spreadDone - 46, magnitude: clampedMag, bin: corrected)
                )
            }
        }

        return AcousticSignature(sampleCount: sampleCount, bands: bands)
    }

    // MARK: - Wire format

    func toBinary() -> Data {
        var bytes = Data()
        bytes.reserveCapacity(56)

        func appendLE(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
        }
        func appendLE16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
        }

        // Header: 14 UInt32 little-endian words (56 bytes). Words 1, 2 and 13
        // are patched after the band sections are appended.
        appendLE(0xcafe2580)
        appendLE(0)
        appendLE(0)
        appendLE(0x94119c00)
        appendLE(0)
        appendLE(0)
        appendLE(0)
        appendLE(3 << 27)
        appendLE(0)
        appendLE(0)
        appendLE(self.sampleCount &+ UInt32(Float(Self.sampleRate) * 0.24))
        appendLE((15 << 19) + 0x40000)
        appendLE(0x40000000)
        appendLE(0)

        for (bandIndex, peaks) in self.bands.enumerated() where !peaks.isEmpty {
            var payload = Data()
            var pass: UInt32 = 0
            for peak in peaks {
                if peak.fftPass &- pass >= 255 {
                    payload.append(UInt8(0xff))
                    var passLE = peak.fftPass.littleEndian
                    withUnsafeBytes(of: &passLE) { payload.append(contentsOf: $0) }
                    pass = peak.fftPass
                }
                payload.append(UInt8(peak.fftPass &- pass))
                var magnitudeLE = peak.magnitude.littleEndian
                withUnsafeBytes(of: &magnitudeLE) { payload.append(contentsOf: $0) }
                var binLE = peak.bin.littleEndian
                withUnsafeBytes(of: &binLE) { payload.append(contentsOf: $0) }
                pass = peak.fftPass
            }

            appendLE(0x60030040 + UInt32(bandIndex))
            appendLE(UInt32(payload.count))
            bytes.append(payload)
            let padding = (4 - payload.count % 4) % 4
            if padding > 0 {
                bytes.append(Data(repeating: 0, count: padding))
            }
        }

        // Patch the length fields and CRC-32.
        var array = [UInt8](bytes)
        let lengthField = UInt32(array.count - 48)
        func writeLE(_ value: UInt32, at offset: Int) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { raw in
                for (index, byte) in raw.enumerated() {
                    array[offset + index] = byte
                }
            }
        }
        writeLE(lengthField, at: 8)
        writeLE(lengthField, at: 52)
        let crc = Self.ieeeCRC32(Data(array[8...]))
        writeLE(crc, at: 4)
        return Data(array)
    }

    func toURI() -> String {
        "data:audio/vnd.shazam.sig;base64,\(self.toBinary().base64EncodedString())"
    }

    static func ieeeCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = 0 &- (crc & 1)
                crc = (crc >> 1) ^ (0xEDB8_8320 & mask)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}

/// Stateful linear resampler that downmixes multi-channel audio to mono
/// 16 kHz. Keeps the fractional read position and the final input sample so
/// consecutive buffers join seamlessly without clicks or drift.
struct MonoResampler16k: Sendable {
    private var fractionalPosition: Double = 0
    private var lastSample: Float = 0
    private var lastInputSampleRate: Double = 0
    // 2nd-order Butterworth anti-aliasing low-pass filter state (fc = 7.2 kHz).
    private var b0: Double = 1
    private var b1: Double = 0
    private var b2: Double = 0
    private var a1: Double = 0
    private var a2: Double = 0
    private var z1: Double = 0
    private var z2: Double = 0

    init() {}

    private mutating func configureLowPass(sampleRate: Double) {
        self.z1 = 0
        self.z2 = 0
        guard sampleRate > 16_000 else {
            self.b0 = 1; self.b1 = 0; self.b2 = 0; self.a1 = 0; self.a2 = 0
            return
        }
        let cutoff = min(7_200.0, sampleRate * 0.45)
        let k = tan(Double.pi * cutoff / sampleRate)
        let norm = 1.0 / (1.0 + sqrt(2.0) * k + k * k)
        self.b0 = k * k * norm
        self.b1 = 2.0 * self.b0
        self.b2 = self.b0
        self.a1 = 2.0 * (k * k - 1.0) * norm
        self.a2 = (1.0 - sqrt(2.0) * k + k * k) * norm
    }

    private mutating func filterSample(_ input: Float) -> Float {
        let x = Double(input.isFinite ? input : 0)
        let y = self.b0 * x + self.z1
        self.z1 = self.b1 * x - self.a1 * y + self.z2
        self.z2 = self.b2 * x - self.a2 * y
        return Float(y)
    }

    mutating func append(buffer: AVAudioPCMBuffer) -> [Float] {
        guard buffer.frameLength > 0,
              let channelData = buffer.floatChannelData,
              buffer.format.channelCount > 0
        else { return [] }

        let channelCount = Int(buffer.format.channelCount)
        let stride = buffer.stride
        var mono = [Float]()
        mono.reserveCapacity(Int(buffer.frameLength))
        for frame in 0..<Int(buffer.frameLength) {
            var sum: Float = 0
            for channel in 0..<channelCount {
                let sample = channelData[channel][frame * stride]
                sum += sample.isFinite ? sample : 0
            }
            mono.append(sum / Float(channelCount))
        }
        return self.append(monoSamples: mono, inputSampleRate: buffer.format.sampleRate)
    }

    mutating func append(monoSamples: [Float], inputSampleRate: Double) -> [Float] {
        guard !monoSamples.isEmpty, inputSampleRate > 0, inputSampleRate.isFinite else { return [] }

        if inputSampleRate != self.lastInputSampleRate {
            self.lastInputSampleRate = inputSampleRate
            self.fractionalPosition = 0
            self.lastSample = 0
            self.configureLowPass(sampleRate: inputSampleRate)
        }

        if inputSampleRate == 16_000 {
            self.lastSample = monoSamples.last ?? 0
            self.fractionalPosition = 0
            return monoSamples
        }

        let filtered: [Float] = inputSampleRate > 16_000
            ? monoSamples.map { self.filterSample($0) }
            : monoSamples

        let step = inputSampleRate / 16_000.0
        var output = [Float]()
        var position = self.fractionalPosition

        func sample(at index: Int) -> Float {
            if index < 0 { return self.lastSample }
            if index < filtered.count { return filtered[index] }
            return self.lastSample
        }

        while position < Double(filtered.count) {
            let lower = Int(position.rounded(.down))
            let fraction = position - Double(lower)
            // The upper neighbour belongs to the next buffer; defer this
            // output until that buffer arrives.
            if fraction > 0, lower + 1 >= filtered.count { break }
            let first = sample(at: lower)
            let second = sample(at: lower + 1)
            let value = Double(first) + (Double(second) - Double(first)) * fraction
            output.append(value.isFinite ? Float(value) : 0)
            position += step
        }

        self.fractionalPosition = position - Double(filtered.count)
        self.lastSample = filtered.last ?? self.lastSample
        return output
    }
}
