import CoreAudio
import Foundation

/// A process that is registered with the audio system (a HAL "process object").
struct HALProcess: Hashable, Sendable {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String?
    let isRunningOutput: Bool

    static func all() -> [HALProcess] {
        let ids = (try? AudioObjectID.system.array(
            AudioObjectPropertyAddress(kAudioHardwarePropertyProcessObjectList),
            of: AudioObjectID.self
        )) ?? []
        return ids.compactMap(HALProcess.init(objectID:))
    }

    init?(objectID: AudioObjectID) {
        guard let pid = try? objectID.value(
            AudioObjectPropertyAddress(kAudioProcessPropertyPID), default: pid_t(-1)
        ), pid > 0 else { return nil }
        self.objectID = objectID
        self.pid = pid
        let bundleID = try? objectID.string(AudioObjectPropertyAddress(kAudioProcessPropertyBundleID))
        self.bundleID = (bundleID?.isEmpty ?? true) ? nil : bundleID
        let running = try? objectID.value(
            AudioObjectPropertyAddress(kAudioProcessPropertyIsRunningOutput), default: UInt32(0)
        )
        self.isRunningOutput = (running ?? 0) != 0
    }
}
