import AppKit
import Observation

/// One row in the mixer: an app and all of its audio processes.
@MainActor
@Observable
final class MixerApp: Identifiable {
    let id: String
    let name: String
    let icon: NSImage

    /// The highest volume when volume above 100 % is allowed.
    static let boostCeiling: Float = 2

    /// The volume as a fraction: 1 is 100 %. Up to `boostCeiling` when boost is allowed.
    var volume: Float
    var isMuted: Bool
    var isPlaying = false
    /// Smoothed output level from 0 to 1, for the level meter.
    var level: Float = 0

    /// True when the app has a custom volume that Faderbar failed to apply.
    var hasError = false
    /// True while the limiter holds a boosted app's level down.
    var isLimiting = false

    @ObservationIgnored var processes: [HALProcess] = []
    @ObservationIgnored var tap: ProcessTap?
    /// Watches the tap's aggregate device for interruptions.
    @ObservationIgnored var tapListeners: [PropertyListener] = []
    /// Stops audio IO a few seconds after the app went quiet.
    @ObservationIgnored var pendingStop: Task<Void, Never>?
    /// Set when taking control of this app failed, to the device and processes it
    /// failed for. Control is not attempted again until one of them changes or the
    /// user touches the app's controls, so a failing app is not muted over and over.
    @ObservationIgnored var blockedSignature: String?
    /// The volume to return to when unmuting a slider that was dragged to zero.
    @ObservationIgnored var volumeBeforeEdit: Float?
    /// Meter updates left before `isLimiting` turns off again, so it does not flicker.
    @ObservationIgnored var limitHold = 0

    init(owner: AppResolver.Owner, volume: Float, isMuted: Bool) {
        self.id = owner.id
        self.name = owner.name
        self.icon = owner.icon
        self.volume = volume
        self.isMuted = isMuted
    }

    var isAdjusted: Bool { Self.isAdjusted(volume: volume, isMuted: isMuted) }

    nonisolated static func isAdjusted(volume: Float, isMuted: Bool) -> Bool {
        isMuted || abs(volume - 1) > 0.005
    }

    /// The linear gain for the current slider position. Squaring the position makes
    /// the slider feel even across its range, like the system volume slider.
    /// 200 % is a gain of 4 (+12 dB), the mirror image of 50 % (-12 dB).
    var gain: Float { isMuted ? 0 : volume * volume }
}
