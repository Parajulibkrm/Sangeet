import Accelerate
import AVFoundation
import CoreMedia
import Foundation
import MediaToolbox
import os

/// Shared, lock-protected spectrum magnitudes fed by the real-time tap
/// and read by SwiftUI. FFT work only happens while at least one view
/// is observing; `publish` never blocks the audio thread.
final class AudioSpectrumState: @unchecked Sendable {
    static let shared = AudioSpectrumState()
    static let bandCount = 16

    private struct State {
        var observerCount: Int = 0
        var bands: [Float] = [Float](repeating: 0, count: AudioSpectrumState.bandCount)
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private init() {}

    var isObserved: Bool {
        // Non-blocking: on contention, report unobserved so the tap skips FFT.
        self.lock.withLockIfAvailable { $0.observerCount > 0 } ?? false
    }

    func beginObserving() {
        self.lock.withLock { $0.observerCount += 1 }
    }

    func endObserving() {
        self.lock.withLock { state in
            state.observerCount = max(0, state.observerCount - 1)
            if state.observerCount == 0 {
                for index in state.bands.indices { state.bands[index] = 0 }
            }
        }
    }

    func readBands() -> [Float] {
        self.lock.withLock { state in
            guard state.observerCount > 0, state.bands.count == Self.bandCount else {
                return [Float](repeating: 0, count: Self.bandCount)
            }
            return state.bands
        }
    }

    /// Lock-free publish from the real-time thread: skips silently when
    /// contended, applies attack/release smoothing so bars glide.
    func publish(_ newBands: [Float]) {
        self.lock.withLockIfAvailable { state in
            guard state.observerCount > 0 else { return }
            for index in 0 ..< min(Self.bandCount, state.bands.count, newBands.count) {
                let target = min(max(newBands[index], 0), 1)
                let current = state.bands[index]
                let coefficient: Float = target > current ? 0.6 : 0.25
                state.bands[index] = min(max(current + coefficient * (target - current), 0), 1)
            }
        }
    }

    func reset() {
        self.lock.withLockIfAvailable { state in
            for index in state.bands.indices { state.bands[index] = 0 }
        }
    }
}

/// Lock-protected DSP state shared between the app (main actor) and the
/// real-time `MTAudioProcessingTap` process callbacks.
final class AudioDSPState: @unchecked Sendable {
    static let shared = AudioDSPState()

    struct Snapshot: Sendable {
        var eq: EQSettings
        var loudnessNormalizationEnabled: Bool
        var loudnessDB: Float?
        var fadeGain: Float = 1.0

        static let passthrough = Snapshot(eq: .flat, loudnessNormalizationEnabled: false, loudnessDB: nil)

        /// Linear gain bringing a track measured relative to YouTube's
        /// -14 LUFS target to that target, clamped to a sane range.
        func loudnessGain(effectiveDB: Float?) -> Float {
            guard self.loudnessNormalizationEnabled, let db = effectiveDB else { return 1 }
            let gain = powf(10, -db / 20)
            return min(max(gain, 0.25), 2.0)
        }
    }

    private struct State {
        var eq: EQSettings = .flat
        var loudnessNormalizationEnabled: Bool = false
        var loudnessDB: Float?
        var fadeGain: Float = 1.0
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let processingFlag = OSAllocatedUnfairLock<Bool>(initialState: false)

    private init() {}

    /// Whether any tap has processed audio frames recently (set from the
    /// real-time callback; never blocks it).
    var isProcessingAudio: Bool {
        self.processingFlag.withLock { $0 }
    }

    func updateEQ(_ settings: EQSettings) {
        self.lock.withLock { $0.eq = settings }
    }

    func setLoudnessNormalizationEnabled(_ enabled: Bool) {
        self.lock.withLock { $0.loudnessNormalizationEnabled = enabled }
    }

    func setLoudnessDB(_ loudnessDB: Float?) {
        self.lock.withLock { $0.loudnessDB = loudnessDB }
    }

    func setFadeGain(_ gain: Float) {
        let clamped = min(max(gain, 0), 1)
        self.lock.withLock { $0.fadeGain = clamped }
    }

    /// Lock-free read used by the tap process callback. Returns `nil` when
    /// the lock is contended so the caller can reuse its previous snapshot.
    func snapshot() -> Snapshot? {
        self.lock.withLockIfAvailable { state in
            Snapshot(eq: state.eq, loudnessNormalizationEnabled: state.loudnessNormalizationEnabled, loudnessDB: state.loudnessDB, fadeGain: state.fadeGain)
        }
    }

    func noteProcessingAudio() {
        self.processingFlag.withLockIfAvailable { $0 = true }
    }
}

enum AudioProcessingTapFactory {
    static func makeAudioMix(for asset: AVAsset, loudnessDB: Float?) async -> AVAudioMix? {
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            return nil
        }
        guard let track = tracks.first else { return nil }

        let context = TapContext(loudnessDB: loudnessDB)
        guard let tap = Self.createTap(context: context) else { return nil }

        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    private static func createTap(context: TapContext) -> MTAudioProcessingTap? {
        let retained = Unmanaged.passRetained(context)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: retained.toOpaque(),
            init: Self.tapInit,
            finalize: Self.tapFinalize,
            prepare: Self.tapPrepare,
            unprepare: Self.tapUnprepare,
            process: Self.tapProcess
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            MTAudioProcessingTapCreationFlags(kMTAudioProcessingTapCreationFlag_PreEffects),
            &tap
        )
        guard status == noErr, let tap else {
            // Creation failed before the tap took ownership: balance the retain.
            _ = retained.takeRetainedValue()
            return nil
        }
        return tap
    }

    // MARK: - MTAudioProcessingTap callbacks

    private static func context(for tap: MTAudioProcessingTap) -> TapContext {
        Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }

    private static let tapInit: MTAudioProcessingTapInitCallback = { _, clientInfo, storage in
        storage.pointee = clientInfo
    }

    private static let tapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
        let storage = MTAudioProcessingTapGetStorage(tap)
        _ = Unmanaged<TapContext>.fromOpaque(storage).takeRetainedValue()
    }

    private static let tapPrepare: MTAudioProcessingTapPrepareCallback = { tap, _, format in
        let context = Self.context(for: tap)
        let description = format.pointee
        context.configure(
            sampleRate: Float(description.mSampleRate),
            channelCount: Int(description.mChannelsPerFrame),
            isFloat32: description.mFormatID == kAudioFormatLinearPCM
                && (description.mFormatFlags & kAudioFormatFlagIsFloat) != 0
                && description.mBitsPerChannel == 32,
            isNonInterleaved: (description.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        )
    }

    private static let tapUnprepare: MTAudioProcessingTapUnprepareCallback = { tap in
        Self.context(for: tap).resetConfiguration()
    }

    private static let tapProcess: MTAudioProcessingTapProcessCallback = { tap, numberFrames, _, bufferList, numberFramesOut, flagsOut in
        var sourceFlags = MTAudioProcessingTapFlags(0)
        var framesOut: CMItemCount = 0
        let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferList, &sourceFlags, nil, &framesOut)
        flagsOut.pointee = sourceFlags
        numberFramesOut.pointee = framesOut
        guard status == noErr, framesOut > 0 else { return }

        let context = Self.context(for: tap)
        AudioDSPState.shared.noteProcessingAudio()
        context.process(bufferList: bufferList, frameCount: Int(framesOut))
    }
}

/// Process-wide immutable FFT setup and Hann window, created once for the
/// lifetime of the process and shared by every tap. The setup is treated as
/// read-only after creation and is intentionally never destroyed.
private final class SharedSpectrumFFT: @unchecked Sendable {
    static let shared = SharedSpectrumFFT()

    let setup: FFTSetup?
    let hannWindow: UnsafePointer<Float>

    private init() {
        self.setup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))
        let window = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        vDSP_hann_window(window, vDSP_Length(512), Int32(vDSP_HANN_NORM))
        self.hannWindow = UnsafePointer(window)
    }
}

/// Per-tap processing state. Owned by the tap for its whole lifetime; the
/// callbacks for a single tap are serialized by AVFoundation.
private final class TapContext: @unchecked Sendable {
    let filters: [BiquadFilter]
    let loudnessDB: Float?

    private var sampleRate: Float = 0
    private var channelCount: Int = 2
    private var isFloat32 = true
    private var isNonInterleaved = true
    private var lastEQ: EQSettings?
    private var lastSnapshot = AudioDSPState.Snapshot.passthrough

    // FFT scratch is allocated lazily, only when a spectrum visualizer is
    // actually observing (see `publishSpectrum`); the render callback
    // performs no heap allocations. The FFT setup and Hann window are
    // shared process-wide via `SharedSpectrumFFT`.
    private static let fftSize = 512
    private static let fftLog2Size: vDSP_Length = 9
    private var fftReal: UnsafeMutablePointer<Float>?
    private var fftImag: UnsafeMutablePointer<Float>?
    private var fftMagnitudes: UnsafeMutablePointer<Float>?
    private var bandScratch: [Float] = [Float](repeating: 0, count: AudioSpectrumState.bandCount)
    private var bandRanges: [(lower: Int, upper: Int)] = Array(repeating: (lower: 1, upper: 1), count: AudioSpectrumState.bandCount)
    private var lastBandSampleRate: Float = 0

    // Reusable de-interleaving scratch for mono/stereo interleaved buffers,
    // pre-allocated once here and only grown (once) if a larger-than-capacity
    // callback ever arrives, instead of allocating on every callback.
    private var interleavedLeft: UnsafeMutablePointer<Float>?
    private var interleavedRight: UnsafeMutablePointer<Float>?
    private var interleavedCapacity: Int = 0

    init(loudnessDB: Float?) {
        self.loudnessDB = loudnessDB
        self.filters = EQBand.defaultBands.map { BiquadFilter(band: $0) }
    }

    deinit {
        self.fftReal?.deallocate()
        self.fftImag?.deallocate()
        self.fftMagnitudes?.deallocate()
        self.interleavedLeft?.deallocate()
        self.interleavedRight?.deallocate()
    }

    private func ensureInterleavedCapacity(_ frameCount: Int) {
        guard frameCount > self.interleavedCapacity || self.interleavedLeft == nil || self.interleavedRight == nil else { return }
        let capacity = max(frameCount, self.interleavedCapacity)
        let newLeft = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let newRight = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        self.interleavedLeft?.deallocate()
        self.interleavedRight?.deallocate()
        self.interleavedLeft = newLeft
        self.interleavedRight = newRight
        self.interleavedCapacity = capacity
    }

    func configure(sampleRate: Float, channelCount: Int, isFloat32: Bool, isNonInterleaved: Bool) {
        self.sampleRate = sampleRate
        self.channelCount = max(1, channelCount)
        self.isFloat32 = isFloat32
        self.isNonInterleaved = isNonInterleaved
        if !isNonInterleaved {
            self.ensureInterleavedCapacity(4096)
        }
        let snapshot = AudioDSPState.shared.snapshot() ?? self.lastSnapshot
        self.lastSnapshot = snapshot
        self.apply(eq: snapshot.eq, force: true)
        self.recomputeBandRangesIfNeeded()
    }

    private func recomputeBandRangesIfNeeded() {
        guard self.sampleRate > 0, self.sampleRate != self.lastBandSampleRate else { return }
        self.lastBandSampleRate = self.sampleRate
        let binWidth = self.sampleRate / Float(Self.fftSize)
        let minFrequency: Float = 60
        let maxFrequency: Float = 16_000
        for band in 0 ..< AudioSpectrumState.bandCount {
            let lowerHz = minFrequency * powf(maxFrequency / minFrequency, Float(band) / Float(AudioSpectrumState.bandCount))
            let upperHz = minFrequency * powf(maxFrequency / minFrequency, Float(band + 1) / Float(AudioSpectrumState.bandCount))
            let lower = max(1, min(Self.fftSize / 2 - 1, Int(lowerHz / binWidth)))
            let upper = max(lower + 1, min(Self.fftSize / 2, Int(upperHz / binWidth) + 1))
            self.bandRanges[band] = (lower: lower, upper: upper)
        }
    }

    func resetConfiguration() {
        self.lastEQ = nil
    }

    func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        guard self.isFloat32, frameCount > 0 else { return }

        if let snapshot = AudioDSPState.shared.snapshot() {
            self.lastSnapshot = snapshot
        }
        let snapshot = self.lastSnapshot
        let eqEnabled = snapshot.eq.isEnabled
        let loudnessGain = snapshot.loudnessGain(effectiveDB: self.loudnessDB ?? snapshot.loudnessDB)
        let fadeGain = snapshot.fadeGain
        if eqEnabled || loudnessGain != 1 || fadeGain != 1 {
            if eqEnabled {
                self.apply(eq: snapshot.eq, force: false)
            }
            let eqGain: Float = eqEnabled ? powf(10, (snapshot.eq.preampDB + snapshot.eq.autoTrimDB) / 20) : 1
            let gain = eqGain * loudnessGain * fadeGain

            if self.isNonInterleaved {
                self.processNonInterleaved(bufferList: bufferList, frameCount: frameCount, applyEQ: eqEnabled, gain: gain)
            } else {
                self.processInterleaved(bufferList: bufferList, frameCount: frameCount, applyEQ: eqEnabled, gain: gain)
            }
        }

        // Runs even on EQ passthrough, but only while a view observes;
        // otherwise this is a single fast non-blocking check.
        if AudioSpectrumState.shared.isObserved {
            self.publishSpectrum(bufferList: bufferList, frameCount: frameCount)
        }
    }

    /// Copies up to 512 mono samples into the pre-allocated split-complex
    /// buffers, runs the real FFT, maps magnitudes logarithmically into
    /// 16 bands (60 Hz–16 kHz), and publishes normalized 0...1 values.
    private func publishSpectrum(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        guard let fftSetup = SharedSpectrumFFT.shared.setup, self.sampleRate > 0, frameCount > 0 else { return }
        self.recomputeBandRangesIfNeeded()

        let size = Self.fftSize
        let half = size / 2
        let count = min(frameCount, size)

        // Lazily allocate the per-tap FFT scratch only now that a spectrum
        // visualizer is actually observing and publishing is happening.
        if self.fftReal == nil {
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: half)
            pointer.initialize(repeating: 0, count: half)
            self.fftReal = pointer
        }
        if self.fftImag == nil {
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: half)
            pointer.initialize(repeating: 0, count: half)
            self.fftImag = pointer
        }
        if self.fftMagnitudes == nil {
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: half)
            pointer.initialize(repeating: 0, count: half)
            self.fftMagnitudes = pointer
        }
        guard let fftReal = self.fftReal, let fftImag = self.fftImag, let fftMagnitudes = self.fftMagnitudes else { return }
        let hannWindow = SharedSpectrumFFT.shared.hannWindow
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard let firstBuffer = buffers.first, let firstData = firstBuffer.mData else { return }
        let channels = max(1, self.channelCount)

        // Pack even/odd mono samples (Hann-windowed) for vDSP_fft_zrip.
        for index in 0 ..< half {
            let evenIndex = index * 2
            let oddIndex = evenIndex + 1
            var evenSample: Float = 0
            var oddSample: Float = 0
            if evenIndex < count {
                evenSample = self.monoSample(firstData: firstData, buffers: buffers, frame: evenIndex, channels: channels)
            }
            if oddIndex < count {
                oddSample = self.monoSample(firstData: firstData, buffers: buffers, frame: oddIndex, channels: channels)
            }
            fftReal[index] = evenSample * hannWindow[evenIndex]
            fftImag[index] = oddSample * hannWindow[oddIndex]
        }

        var splitComplex = DSPSplitComplex(realp: fftReal, imagp: fftImag)
        vDSP_fft_zrip(fftSetup, &splitComplex, 1, Self.fftLog2Size, FFTDirection(kFFTDirection_Forward))
        vDSP_zvabs(&splitComplex, 1, fftMagnitudes, 1, vDSP_Length(half))

        for band in 0 ..< AudioSpectrumState.bandCount {
            let range = self.bandRanges[band]
            let lower = max(1, range.lower)
            let upper = min(half, max(lower + 1, range.upper))
            var peak: Float = 0
            for bin in lower ..< upper {
                let magnitude = fftMagnitudes[bin]
                if magnitude > peak { peak = magnitude }
            }
            // Normalize: a full-scale component lands near N/4 after the
            // Hann window; map -60...0 dBFS onto 0...1.
            let scaled = peak / (Float(size) / 4)
            let decibels = 20 * log10f(max(scaled, 1e-6))
            self.bandScratch[band] = min(max((decibels + 60) / 60, 0), 1)
        }
        AudioSpectrumState.shared.publish(self.bandScratch)
    }

    private func monoSample(firstData: UnsafeRawPointer, buffers: UnsafeMutableAudioBufferListPointer, frame: Int, channels: Int) -> Float {
        if self.isNonInterleaved {
            var sum: Float = 0
            var validChannels = 0
            for buffer in buffers {
                guard let pointer = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                sum += pointer[frame]
                validChannels += 1
            }
            guard validChannels > 0 else { return 0 }
            return sum / Float(validChannels)
        }
        let base = firstData.assumingMemoryBound(to: Float.self)
        if channels > 1 {
            return (base[frame * channels] + base[frame * channels + 1]) * 0.5
        }
        return base[frame]
    }

    private func apply(eq: EQSettings, force: Bool) {
        guard self.sampleRate > 0, force || self.lastEQ != eq else { return }
        self.lastEQ = eq
        for (index, filter) in self.filters.enumerated() {
            let gainDB = eq.bandGainsDB.indices.contains(index) ? eq.bandGainsDB[index] : 0
            filter.configure(gainDB: gainDB, sampleRate: self.sampleRate)
        }
    }

    private func runFilters(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>?, frameCount: Int) {
        for filter in self.filters {
            filter.process(left, right, frameCount: frameCount)
        }
    }

    private func processNonInterleaved(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int, applyEQ: Bool, gain: Float) {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard let firstBuffer = buffers.first,
              let left = firstBuffer.mData?.assumingMemoryBound(to: Float.self)
        else { return }
        let right: UnsafeMutablePointer<Float>? = buffers.count > 1
            ? buffers[1].mData?.assumingMemoryBound(to: Float.self)
            : nil

        if applyEQ {
            self.runFilters(left: left, right: right, frameCount: frameCount)
        }
        for buffer in buffers {
            guard let pointer = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            Self.applyGainAndLimit(pointer, sampleCount: frameCount, stride: 1, gain: gain)
        }
    }

    private func processInterleaved(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int, applyEQ: Bool, gain: Float) {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard let base = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return }
        let channels = max(1, self.channelCount)

        if applyEQ {
            self.ensureInterleavedCapacity(frameCount)
            guard let left = self.interleavedLeft else { return }
            for index in 0 ..< frameCount {
                left[index] = base[index * channels]
            }
            if channels > 1 {
                guard let right = self.interleavedRight else { return }
                for index in 0 ..< frameCount {
                    right[index] = base[index * channels + 1]
                }
                self.runFilters(left: left, right: right, frameCount: frameCount)
                for index in 0 ..< frameCount {
                    base[index * channels] = left[index]
                    base[index * channels + 1] = right[index]
                }
            } else {
                self.runFilters(left: left, right: nil, frameCount: frameCount)
                for index in 0 ..< frameCount {
                    base[index] = left[index]
                }
            }
        }
        Self.applyGainAndLimit(base, sampleCount: frameCount * channels, stride: 1, gain: gain)
    }

    private static func applyGainAndLimit(_ samples: UnsafeMutablePointer<Float>, sampleCount: Int, stride: Int, gain: Float) {
        guard sampleCount > 0 else { return }
        if gain != 1 {
            var scaledGain = gain
            vDSP_vsmul(samples, vDSP_Stride(stride), &scaledGain, samples, vDSP_Stride(stride), vDSP_Length(sampleCount))
        }
        var peak: Float = 0
        vDSP_maxmgv(samples, vDSP_Stride(stride), &peak, vDSP_Length(sampleCount))
        guard peak > 0.95 else { return }
        // The buffer has already been scaled by `gain` via `vDSP_vsmul`
        // above, so the soft limiter runs on the gained samples directly.
        for index in 0 ..< sampleCount {
            let offset = index * stride
            samples[offset] = self.softLimit(samples[offset])
        }
    }

    /// Smooth soft-clipping limiter: linear below the knee, tanh shoulder
    /// approaching ±1 above it, so boosted EQ never harshly clips.
    private static func softLimit(_ sample: Float) -> Float {
        let knee: Float = 0.95
        let magnitude = abs(sample)
        guard magnitude > knee else { return sample }
        let shoulder = knee + (1 - knee) * tanhf((magnitude - knee) / (1 - knee))
        return sample < 0 ? -shoulder : shoulder
    }
}
