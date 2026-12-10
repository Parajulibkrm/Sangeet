import AVFoundation
import CoreMedia
import Foundation
import MediaToolbox
import os

/// Lock-protected DSP state shared between the app (main actor) and the
/// real-time `MTAudioProcessingTap` process callbacks.
final class AudioDSPState: @unchecked Sendable {
    static let shared = AudioDSPState()

    struct Snapshot: Sendable {
        var eq: EQSettings
        var loudnessNormalizationEnabled: Bool
        var loudnessDB: Float?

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

    /// Lock-free read used by the tap process callback. Returns `nil` when
    /// the lock is contended so the caller can reuse its previous snapshot.
    func snapshot() -> Snapshot? {
        self.lock.withLockIfAvailable { state in
            Snapshot(eq: state.eq, loudnessNormalizationEnabled: state.loudnessNormalizationEnabled, loudnessDB: state.loudnessDB)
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

    init(loudnessDB: Float?) {
        self.loudnessDB = loudnessDB
        self.filters = EQBand.defaultBands.map { BiquadFilter(band: $0) }
    }

    func configure(sampleRate: Float, channelCount: Int, isFloat32: Bool, isNonInterleaved: Bool) {
        self.sampleRate = sampleRate
        self.channelCount = max(1, channelCount)
        self.isFloat32 = isFloat32
        self.isNonInterleaved = isNonInterleaved
        let snapshot = AudioDSPState.shared.snapshot() ?? self.lastSnapshot
        self.lastSnapshot = snapshot
        self.apply(eq: snapshot.eq, force: true)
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
        guard eqEnabled || loudnessGain != 1 else { return }

        if eqEnabled {
            self.apply(eq: snapshot.eq, force: false)
        }
        let eqGain: Float = eqEnabled ? powf(10, (snapshot.eq.preampDB + snapshot.eq.autoTrimDB) / 20) : 1
        let gain = eqGain * loudnessGain

        if self.isNonInterleaved {
            self.processNonInterleaved(bufferList: bufferList, frameCount: frameCount, applyEQ: eqEnabled, gain: gain)
        } else {
            self.processInterleaved(bufferList: bufferList, frameCount: frameCount, applyEQ: eqEnabled, gain: gain)
        }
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
        var channelPointers: [UnsafeMutablePointer<Float>] = []
        channelPointers.reserveCapacity(buffers.count)
        for buffer in buffers {
            guard let pointer = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
            channelPointers.append(pointer)
        }
        guard let left = channelPointers.first else { return }

        if applyEQ {
            self.runFilters(left: left, right: channelPointers.count > 1 ? channelPointers[1] : nil, frameCount: frameCount)
        }
        for pointer in channelPointers {
            Self.applyGainAndLimit(pointer, sampleCount: frameCount, stride: 1, gain: gain)
        }
    }

    private func processInterleaved(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int, applyEQ: Bool, gain: Float) {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard let base = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return }
        let channels = max(1, self.channelCount)

        if applyEQ {
            let left = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
            defer { left.deallocate() }
            for index in 0 ..< frameCount {
                left[index] = base[index * channels]
            }
            if channels > 1 {
                let right = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
                defer { right.deallocate() }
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
        for index in 0 ..< sampleCount {
            let offset = index * stride
            samples[offset] = self.softLimit(samples[offset] * gain)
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
