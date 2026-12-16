import AVFoundation
import CoreAudio
import Foundation
import Observation

struct AudioOutputDevice: Identifiable, Hashable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transportType: UInt32
    let isDefault: Bool
    let isWiredHeadphones: Bool

    var symbolName: String {
        AudioOutputDeviceManager.symbolName(
            for: self.name,
            transportType: self.transportType,
            isWiredHeadphones: self.isWiredHeadphones
        )
    }

    var transportLabel: String? {
        switch self.transportType {
        case kAudioDeviceTransportTypeBuiltIn:
            "Built-in"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            "Bluetooth"
        case kAudioDeviceTransportTypeUSB:
            "USB"
        case kAudioDeviceTransportTypeThunderbolt:
            "Thunderbolt"
        case kAudioDeviceTransportTypeHDMI:
            "HDMI"
        case kAudioDeviceTransportTypeDisplayPort:
            "DisplayPort"
        case kAudioDeviceTransportTypeAirPlay:
            "AirPlay"
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate:
            "Virtual"
        case kAudioDeviceTransportTypeFireWire:
            "FireWire"
        case kAudioDeviceTransportTypePCI:
            "PCI"
        default:
            nil
        }
    }
}

/// Owns the list of CoreAudio output devices and the user's pinned output
/// (`selectedDeviceUID`, `nil` = System Default), applied to both native
/// `AVPlayer`s via `audioOutputDeviceUniqueID`.
@MainActor
@Observable
final class AudioOutputDeviceManager {
    static let shared = AudioOutputDeviceManager()
    static let userDefaultsKey = "settings.audioOutputDeviceUID"

    /// `kAudioDevicePropertyDataSource` value (`'hdpn'`) reported while
    /// wired headphones are plugged into the built-in output.
    nonisolated private static let wiredHeadphonesDataSource: UInt32 = 0x6864_706E

    private(set) var devices: [AudioOutputDevice] = []
    private(set) var systemDefaultDevice: AudioOutputDevice?
    private(set) var selectedDeviceUID: String?

    var effectiveDevice: AudioOutputDevice? {
        if let selectedDeviceUID,
           let device = self.devices.first(where: { $0.uid == selectedDeviceUID })
        {
            return device
        }
        return self.systemDefaultDevice
    }

    var isUsingCustomDevice: Bool {
        self.selectedDeviceUID != nil
            && self.devices.contains { $0.uid == self.selectedDeviceUID }
    }

    private let defaults: UserDefaults
    private var isStarted = false
    private var devicesListenerBlock: AudioObjectPropertyListenerBlock?
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.string(forKey: Self.userDefaultsKey)
        self.selectedDeviceUID = stored?.isEmpty == false ? stored : nil
    }

    func start() {
        // Never touch audio hardware from unit tests.
        guard !(UITestConfig.isRunningUnitTests && !UITestConfig.isUITestMode) else { return }
        guard !self.isStarted else { return }
        self.isStarted = true

        self.refreshDevices()
        self.devicesListenerBlock = Self.installHardwareListener(
            selector: kAudioHardwarePropertyDevices
        ) { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshDevices()
            }
        }
        self.defaultOutputListenerBlock = Self.installHardwareListener(
            selector: kAudioHardwarePropertyDefaultOutputDevice
        ) { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshDevices()
            }
        }
        self.applyCurrentSelection()
    }

    func stop() {
        if let devicesListenerBlock = self.devicesListenerBlock {
            Self.removeHardwareListener(
                selector: kAudioHardwarePropertyDevices,
                block: devicesListenerBlock
            )
            self.devicesListenerBlock = nil
        }
        if let defaultOutputListenerBlock = self.defaultOutputListenerBlock {
            Self.removeHardwareListener(
                selector: kAudioHardwarePropertyDefaultOutputDevice,
                block: defaultOutputListenerBlock
            )
            self.defaultOutputListenerBlock = nil
        }
        self.isStarted = false
    }

    func refreshDevices() {
        guard !(UITestConfig.isRunningUnitTests && !UITestConfig.isUITestMode) else { return }

        let enumerated = Self.enumerateOutputDevices()
        self.devices = enumerated
        self.systemDefaultDevice = enumerated.first(where: \.isDefault)
        self.applyCurrentSelection()
    }

    func selectDevice(uid: String?) {
        let trimmed = uid?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedUID = trimmed?.isEmpty == false ? trimmed : nil
        self.defaults.set(normalizedUID ?? "", forKey: Self.userDefaultsKey)
        self.selectedDeviceUID = normalizedUID
        self.applyCurrentSelection()
    }

    func applyCurrentSelection() {
        // A pinned device that is no longer present falls back to System
        // Default (`nil`) rather than stalling audio on a missing output.
        let resolvedUID =
            self.selectedDeviceUID.flatMap { selectedUID in
                self.devices.contains { $0.uid == selectedUID } ? selectedUID : nil
            }
        NativeMusicPlayer.shared.avPlayer.audioOutputDeviceUniqueID = resolvedUID
        NativeYouTubePlayer.shared.avPlayer.audioOutputDeviceUniqueID = resolvedUID
    }

    // MARK: - Pure helpers (unit-testable)

    nonisolated static func shouldIncludeDevice(uid: String, outputChannels: Int) -> Bool {
        guard outputChannels > 0, !uid.isEmpty else { return false }
        guard !uid.hasPrefix("io.veez.sangeet.recog-tap.") else { return false }
        guard !uid.hasPrefix("CADefaultDeviceAggregate") else { return false }
        return true
    }

    nonisolated static func symbolName(
        for name: String,
        transportType: UInt32,
        isWiredHeadphones: Bool
    ) -> String {
        if isWiredHeadphones {
            return "headphones"
        }

        let lowercasedName = name.lowercased()
        if lowercasedName.contains("airpods max") {
            return "airpodsmax"
        }
        if lowercasedName.contains("airpods") {
            return "airpodspro"
        }
        if lowercasedName.contains("homepod") {
            return "homepod.fill"
        }

        switch transportType {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            if lowercasedName.contains("speaker") || lowercasedName.contains("soundbar") {
                return "hifispeaker.fill"
            }
            return "headphones"
        case kAudioDeviceTransportTypeBuiltIn:
            return "macbook"
        case kAudioDeviceTransportTypeUSB,
             kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypeFireWire,
             kAudioDeviceTransportTypePCI:
            if lowercasedName.contains("headphone") || lowercasedName.contains("headset") {
                return "headphones"
            }
            return "hifispeaker"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return "display"
        case kAudioDeviceTransportTypeAirPlay:
            return "airplayaudio"
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate:
            return "waveform.circle"
        default:
            return "speaker.wave.2"
        }
    }

    // MARK: - CoreAudio enumeration (nonisolated)

    nonisolated private static func enumerateOutputDevices() -> [AudioOutputDevice] {
        let defaultID = Self.readUInt32(
            AudioObjectID(kAudioObjectSystemObject),
            kAudioHardwarePropertyDefaultOutputDevice,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? kAudioObjectUnknown

        var devices: [AudioOutputDevice] = []
        for deviceID in Self.allDeviceIDs() where deviceID != kAudioObjectUnknown {
            let uid = Self.readString(
                deviceID,
                selector: kAudioDevicePropertyDeviceUID,
                scope: kAudioObjectPropertyScopeGlobal
            ) ?? ""
            let name = Self.readString(
                deviceID,
                selector: kAudioObjectPropertyName,
                scope: kAudioObjectPropertyScopeGlobal
            ) ?? uid

            let outputChannels = Self.outputChannelCount(for: deviceID)
            guard Self.shouldIncludeDevice(uid: uid, outputChannels: outputChannels) else {
                continue
            }

            let transportType = Self.readUInt32(
                deviceID,
                kAudioDevicePropertyTransportType,
                scope: kAudioObjectPropertyScopeGlobal
            ) ?? 0
            let isWiredHeadphones =
                transportType == kAudioDeviceTransportTypeBuiltIn
                && Self.dataSourceID(for: deviceID) == Self.wiredHeadphonesDataSource

            devices.append(AudioOutputDevice(
                id: deviceID,
                uid: uid,
                name: name,
                transportType: transportType,
                isDefault: deviceID == defaultID,
                isWiredHeadphones: isWiredHeadphones
            ))
        }

        return devices.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault {
                return lhs.isDefault && !rhs.isDefault
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    nonisolated private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr, size >= UInt32(MemoryLayout<AudioDeviceID>.size) else {
            return []
        }

        var deviceIDs = [AudioDeviceID](
            repeating: kAudioObjectUnknown,
            count: Int(size) / MemoryLayout<AudioDeviceID>.size
        )
        let status = deviceIDs.withUnsafeMutableBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return OSStatus(-1) }
            return AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &size,
                UnsafeMutableRawPointer(baseAddress)
            )
        }
        return status == noErr ? deviceIDs : []
    }

    nonisolated private static func outputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size > 0
        else { return 0 }

        let ptr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { ptr.deallocate() }

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        guard status == noErr else { return 0 }

        let bufferList = UnsafeMutableAudioBufferListPointer(
            ptr.assumingMemoryBound(to: AudioBufferList.self)
        )
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    nonisolated private static func readString(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>? = nil
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    nonisolated private static func dataSourceID(for deviceID: AudioDeviceID) -> UInt32? {
        for scope in [kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeGlobal] {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )

            // The data source is reported as an array of UInt32 item IDs;
            // the first element is the currently selected source.
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
                  size >= UInt32(MemoryLayout<UInt32>.size)
            else { continue }

            var values = [UInt32](
                repeating: 0,
                count: Int(size) / MemoryLayout<UInt32>.size
            )
            let status = values.withUnsafeMutableBufferPointer { buffer in
                guard let baseAddress = buffer.baseAddress else { return OSStatus(-1) }
                return AudioObjectGetPropertyData(
                    deviceID,
                    &address,
                    0,
                    nil,
                    &size,
                    UnsafeMutableRawPointer(baseAddress)
                )
            }
            if status == noErr, let first = values.first {
                return first
            }
        }
        return nil
    }

    nonisolated private static func readUInt32(
        _ objectID: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    // MARK: - Nonisolated CoreAudio listeners
    //
    // Installed from `nonisolated` helpers so the CoreAudio listener blocks
    // never inherit `@MainActor` isolation. The blocks only hop back to the
    // main actor via `Task { @MainActor in ... }`.

    nonisolated private static func installHardwareListener(
        selector: AudioObjectPropertySelector,
        onChange: @escaping @Sendable () -> Void
    ) -> AudioObjectPropertyListenerBlock? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            onChange()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        return status == noErr ? block : nil
    }

    nonisolated private static func removeHardwareListener(
        selector: AudioObjectPropertySelector,
        block: @escaping AudioObjectPropertyListenerBlock
    ) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
    }
}
