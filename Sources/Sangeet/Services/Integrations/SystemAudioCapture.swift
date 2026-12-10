import AudioToolbox
import CoreAudio
import Foundation
import os

final class SystemAudioCapture: @unchecked Sendable {
    enum CaptureError: Error, LocalizedError {
        case unsupported
        case permissionDenied
        case setupFailed(String)

        var errorDescription: String? {
            switch self {
            case .unsupported:
                return "System audio capture is not available on this version of macOS."
            case .permissionDenied:
                return "System Audio access is required to identify Mac audio. Enable Sangeet in System Settings → Privacy & Security → System Audio Recording Only."
            case let .setupFailed(message):
                return message
            }
        }
    }

    private let lock = NSLock()
    private var tapID: AudioObjectID?
    private var aggregateDeviceID: AudioObjectID?
    private var ioProcID: AudioDeviceIOProcID?
    private var queue: DispatchQueue?

    init() {}

    deinit { self.stop() }

    func start(onSamples: @escaping @Sendable ([Float], Double) -> Void) throws {
        self.stop()

        let ownProcessIDs: [AudioObjectID] = self.ownProcessObjectID().map { [$0] } ?? []
        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: ownProcessIDs)
        tapDescription.isPrivate = true
        tapDescription.muteBehavior = .unmuted
        tapDescription.name = "Sangeet System Audio Recognition"

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &tapID)
        guard tapStatus == noErr else {
            throw Self.captureError(for: tapStatus, operation: "AudioHardwareCreateProcessTap")
        }
        guard tapID != kAudioObjectUnknown else {
            throw CaptureError.setupFailed("Could not create a system audio tap.")
        }

        let format = Self.read(tapID, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        let sampleRate: Double = {
            guard let format, format.mSampleRate > 0 else { return 48000 }
            return format.mSampleRate
        }()
        let channels: Int = {
            guard let format, format.mChannelsPerFrame > 0 else { return 2 }
            return Int(format.mChannelsPerFrame)
        }()
        let isNonInterleaved: Bool = {
            guard let format else { return false }
            return (format.mFormatFlags & AudioFormatFlags(kAudioFormatFlagIsNonInterleaved)) != 0
        }()

        guard let tapUID = Self.string(tapID, kAudioTapPropertyUID) else {
            AudioHardwareDestroyProcessTap(tapID)
            throw CaptureError.setupFailed("Could not read the system audio tap identifier.")
        }

        let aggregateDescription: [String: NSObject] = [
            kAudioAggregateDeviceNameKey: "Sangeet Recognition Tap" as NSString,
            kAudioAggregateDeviceUIDKey: "io.veez.sangeet.recog-tap.\(UUID().uuidString)" as NSString,
            kAudioAggregateDeviceIsPrivateKey: NSNumber(value: true),
            kAudioAggregateDeviceTapAutoStartKey: NSNumber(value: true),
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: NSNumber(value: true)] as NSDictionary] as NSArray,
        ]
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        let aggregateStatus = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary,
            &aggregateID
        )
        guard aggregateStatus == noErr, aggregateID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(tapID)
            throw Self.captureError(for: aggregateStatus, operation: "AudioHardwareCreateAggregateDevice")
        }

        let captureQueue = DispatchQueue(label: "io.veez.sangeet.system-audio-capture", qos: .userInitiated)
        var ioProcID: AudioDeviceIOProcID?
        let ioProcStatus = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, captureQueue) { _, inInputData, _, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let mono = Self.monoSamples(
                buffers: buffers,
                channels: channels,
                isNonInterleaved: isNonInterleaved
            )
            guard !mono.isEmpty else { return }
            onSamples(mono, sampleRate)
        }
        guard ioProcStatus == noErr, let ioProcID else {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw Self.captureError(for: ioProcStatus, operation: "AudioDeviceCreateIOProcIDWithBlock")
        }

        let startStatus = AudioDeviceStart(aggregateID, ioProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw Self.captureError(for: startStatus, operation: "AudioDeviceStart")
        }

        self.lock.lock()
        self.tapID = tapID
        self.aggregateDeviceID = aggregateID
        self.ioProcID = ioProcID
        self.queue = captureQueue
        self.lock.unlock()
    }

    func stop() {
        self.lock.lock()
        let tapID = self.tapID
        let aggregateID = self.aggregateDeviceID
        let ioProcID = self.ioProcID
        self.tapID = nil
        self.aggregateDeviceID = nil
        self.ioProcID = nil
        self.queue = nil
        self.lock.unlock()

        if let aggregateID, let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        if let aggregateID {
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if let tapID {
            AudioHardwareDestroyProcessTap(tapID)
        }
    }

    private func ownProcessObjectID() -> AudioObjectID? {
        let pid = ProcessInfo.processInfo.processIdentifier
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var qualifier = pid
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &qualifier) { qualifierPointer in
            withUnsafeMutablePointer(to: &objectID) { objectPointer in
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &address,
                    UInt32(MemoryLayout<pid_t>.size),
                    qualifierPointer,
                    &size,
                    objectPointer
                )
            }
        }
        guard status == noErr, objectID != kAudioObjectUnknown else { return nil }
        return objectID
    }

    private static func captureError(for status: OSStatus, operation: String) -> CaptureError {
        if operation == "AudioHardwareCreateProcessTap" {
            return .permissionDenied
        }
        return .setupFailed("\(operation) failed (\(status)).")
    }

    private static func monoSamples(
        buffers: UnsafeMutableAudioBufferListPointer,
        channels: Int,
        isNonInterleaved: Bool
    ) -> [Float] {
        let channelCount = max(1, channels)
        if isNonInterleaved {
            guard let first = buffers.first else { return [] }
            let frames = first.mDataByteSize > 0
                ? Int(first.mDataByteSize) / MemoryLayout<Float>.size
                : 0
            guard frames > 0 else { return [] }
            var channelPointers: [UnsafePointer<Float>] = []
            channelPointers.reserveCapacity(buffers.count)
            for buffer in buffers {
                if let pointer = buffer.mData?.assumingMemoryBound(to: Float.self) {
                    channelPointers.append(pointer)
                }
            }
            guard !channelPointers.isEmpty else { return [] }
            var mono = [Float]()
            mono.reserveCapacity(frames)
            for frame in 0..<frames {
                var sum: Float = 0
                for pointer in channelPointers {
                    let sample = pointer[frame]
                    sum += sample.isFinite ? sample : 0
                }
                mono.append(sum / Float(channelPointers.count))
            }
            return mono
        }

        guard let first = buffers.first,
              let base = first.mData?.assumingMemoryBound(to: Float.self)
        else { return [] }
        let bytesPerFrame = MemoryLayout<Float>.size * channelCount
        let frames = bytesPerFrame > 0 ? Int(first.mDataByteSize) / bytesPerFrame : 0
        guard frames > 0 else { return [] }
        var mono = [Float]()
        mono.reserveCapacity(frames)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channelCount {
                let sample = base[frame * channelCount + channel]
                sum += sample.isFinite ? sample : 0
            }
            mono.append(sum / Float(channelCount))
        }
        return mono
    }

    private static func read<Value>(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: Value) -> Value? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<Value>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, $0) }
        return status == noErr ? value : nil
    }

    private static func string(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        self.read(objectID, selector, Unmanaged<CFString>?.none)??.takeRetainedValue() as String?
    }
}
