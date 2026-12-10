import AudioToolbox
import CoreAudio
import Foundation

/// A physical or virtual device that can play audio.
struct OutputDevice: Identifiable, Hashable, Sendable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let transportType: UInt32

    init?(id: AudioObjectID) {
        guard id != .unknown,
              let uid = try? id.string(AudioObjectPropertyAddress(kAudioDevicePropertyDeviceUID)),
              !uid.hasPrefix(ProcessTap.aggregateUIDPrefix)
        else { return nil }
        let streams = (try? id.array(
            AudioObjectPropertyAddress(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput),
            of: AudioObjectID.self
        )) ?? []
        guard !streams.isEmpty else { return nil }
        self.id = id
        self.uid = uid
        self.name = (try? id.string(AudioObjectPropertyAddress(kAudioObjectPropertyName))) ?? uid
        self.transportType = (try? id.value(
            AudioObjectPropertyAddress(kAudioDevicePropertyTransportType), default: UInt32(0)
        )) ?? 0
    }

    /// A staged device that is not backed by Core Audio, for the README demo.
    init(demoID id: AudioObjectID, name: String, transportType: UInt32) {
        self.id = id
        self.uid = "demo.\(id)"
        self.name = name
        self.transportType = transportType
    }

    static func all() -> [OutputDevice] {
        let ids = (try? AudioObjectID.system.array(
            AudioObjectPropertyAddress(kAudioHardwarePropertyDevices), of: AudioObjectID.self
        )) ?? []
        return ids.compactMap(OutputDevice.init(id:))
    }

    static func systemDefault() -> OutputDevice? {
        let id = (try? AudioObjectID.system.value(
            AudioObjectPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice), default: AudioObjectID.unknown
        )) ?? .unknown
        return OutputDevice(id: id)
    }

    func makeSystemDefault() {
        try? AudioObjectID.system.set(
            AudioObjectPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice), to: id
        )
    }

    // MARK: Volume

    private static let volumeAddress = AudioObjectPropertyAddress(
        kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput
    )
    private static let muteAddress = AudioObjectPropertyAddress(
        kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput
    )

    var hasVolumeControl: Bool { id.isSettable(Self.volumeAddress) }
    var hasMuteControl: Bool { id.isSettable(Self.muteAddress) }

    var volume: Float {
        get { (try? id.value(Self.volumeAddress, default: Float32(1))) ?? 1 }
        nonmutating set { try? id.set(Self.volumeAddress, to: Float32(min(max(newValue, 0), 1))) }
    }

    var isMuted: Bool {
        get { ((try? id.value(Self.muteAddress, default: UInt32(0))) ?? 0) != 0 }
        nonmutating set { try? id.set(Self.muteAddress, to: UInt32(newValue ? 1 : 0)) }
    }

    /// An SF Symbol that matches the kind of device.
    var symbolName: String {
        let lowercased = name.lowercased()
        if lowercased.contains("airpods max") { return "airpodsmax" }
        if lowercased.contains("airpods pro") { return "airpodspro" }
        if lowercased.contains("airpods") { return "airpods" }
        if lowercased.contains("homepod") { return "homepod.fill" }
        switch transportType {
        case kAudioDeviceTransportTypeBuiltIn:
            return lowercased.contains("headphone") || lowercased.contains("kopfhörer") ? "headphones" : "laptopcomputer"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return "headphones"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return "display"
        case kAudioDeviceTransportTypeAirPlay:
            return "airplayaudio"
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt:
            return "hifispeaker.fill"
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate:
            return "waveform"
        default:
            return "speaker.wave.2.fill"
        }
    }
}
