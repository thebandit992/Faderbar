import CoreAudio
import Foundation
import Synchronization

/// State shared between the main thread and the realtime audio thread.
/// Everything in here is lock-free; the audio thread never allocates or blocks.
final class TapRealtimeState: Sendable {
    private let targetGainBits = Atomic<UInt32>(Float(1).bitPattern)
    private let currentGainBits = Atomic<UInt32>(Float(1).bitPattern)
    private let peakLeftBits = Atomic<UInt32>(0)
    private let peakRightBits = Atomic<UInt32>(0)
    private let mismatchStreak = Atomic<Int>(0)

    /// How many callbacks in a row found the buffers laid out differently than
    /// expected and therefore produced silence. Zero while everything is fine.
    var consecutiveLayoutMismatches: Int { mismatchStreak.load(ordering: .relaxed) }

    @inline(__always)
    fileprivate func noteLayoutMismatch() {
        mismatchStreak.add(1, ordering: .relaxed)
    }

    @inline(__always)
    fileprivate func noteLayoutMatch() {
        if mismatchStreak.load(ordering: .relaxed) != 0 {
            mismatchStreak.store(0, ordering: .relaxed)
        }
    }

    /// The linear gain the audio thread ramps towards.
    var targetGain: Float {
        get { Float(bitPattern: targetGainBits.load(ordering: .relaxed)) }
        set { targetGainBits.store(newValue.bitPattern, ordering: .relaxed) }
    }

    /// Only touched by the audio thread (and before IO starts).
    var currentGain: Float {
        get { Float(bitPattern: currentGainBits.load(ordering: .relaxed)) }
        set { currentGainBits.store(newValue.bitPattern, ordering: .relaxed) }
    }

    /// Returns the highest sample magnitude since the last call and resets it.
    func takePeaks() -> (left: Float, right: Float) {
        (
            Float(bitPattern: peakLeftBits.exchange(0, ordering: .relaxed)),
            Float(bitPattern: peakRightBits.exchange(0, ordering: .relaxed))
        )
    }

    @inline(__always)
    fileprivate func reportPeaks(left: Float, right: Float) {
        if left > Float(bitPattern: peakLeftBits.load(ordering: .relaxed)) {
            peakLeftBits.store(left.bitPattern, ordering: .relaxed)
        }
        if right > Float(bitPattern: peakRightBits.load(ordering: .relaxed)) {
            peakRightBits.store(right.bitPattern, ordering: .relaxed)
        }
    }
}

/// Taps the audio of a set of processes.
///
/// A tap is wrapped in a private aggregate device together with the real output device.
/// In `.control` mode the tapped processes are muted by the system and Faderbar plays
/// their audio back itself, scaled by a gain. In `.monitor` mode the processes keep
/// playing normally and the tap is only used to measure levels.
///
/// The taps belong to the Faderbar process: when it exits, the system destroys them and
/// the processes play at full volume again.
final class ProcessTap {
    enum Mode: Sendable {
        case monitor
        case control
    }

    /// Where the tap's samples are in the input buffers and where they go in the output
    /// buffers. Worked out once on the main thread and captured by the audio callback.
    struct Layout: Sendable {
        /// True for one two-channel buffer, false for two one-channel buffers.
        var tapIsInterleaved = true
        /// Zero-based device channels that carry stereo left and right.
        var leftChannel = 0
        var rightChannel = 1
    }

    static let aggregateUIDPrefix = "app.faderbar.aggregate."

    /// The number of taps created since launch, for the diagnostics.
    static let creationCount = Atomic<Int>(0)

    let state = TapRealtimeState()
    let mode: Mode
    let processObjects: [AudioObjectID]
    let outputDeviceUID: String
    private(set) var isRunning = false
    /// The private aggregate device, for observing interruptions.
    private(set) var aggregateID = AudioObjectID.unknown

    private var tapID = AudioObjectID.unknown
    private var ioProcID: AudioDeviceIOProcID?

    /// - Parameters:
    ///   - gain: The gain to play at.
    ///   - initialGain: The gain the listener hears right now. Playback ramps from it to
    ///     `gain`, so taking over an app that is already playing does not click.
    init(
        processObjects: [AudioObjectID],
        outputDevice: OutputDevice,
        mode: Mode,
        gain: Float,
        initialGain: Float? = nil,
        name: String
    ) throws {
        self.processObjects = processObjects
        self.outputDeviceUID = outputDevice.uid
        self.mode = mode
        state.targetGain = gain
        state.currentGain = initialGain ?? gain

        let description = CATapDescription(stereoMixdownOfProcesses: processObjects)
        description.uuid = UUID()
        description.name = "Faderbar: \(name)"
        description.isPrivate = true
        description.muteBehavior = mode == .control ? .muted : .unmuted

        try check(AudioHardwareCreateProcessTap(description, &tapID), "Creating a process tap")
        Self.creationCount.add(1, ordering: .relaxed)

        do {
            var layout = Layout()

            // The callback reads raw samples, so make sure they are what it expects:
            // 32-bit float stereo. Anything else is refused here, on the main thread,
            // and the app simply keeps playing at full volume.
            let format = try tapID.value(
                AudioObjectPropertyAddress(kAudioTapPropertyFormat), default: AudioStreamBasicDescription()
            )
            guard format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32,
                  format.mChannelsPerFrame == 2
            else {
                throw CoreAudioError(status: kAudioDeviceUnsupportedFormatError, operation: "Checking the tap format")
            }
            layout.tapIsInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0

            // Play on the channels the device uses for stereo, which on audio
            // interfaces are not always the first two.
            let stereoPair = (try? outputDevice.id.array(
                AudioObjectPropertyAddress(
                    kAudioDevicePropertyPreferredChannelsForStereo, scope: kAudioObjectPropertyScopeOutput
                ),
                of: UInt32.self
            )) ?? []
            if stereoPair.count == 2, stereoPair[0] > 0, stereoPair[1] > 0 {
                layout.leftChannel = Int(stereoPair[0]) - 1
                layout.rightChannel = Int(stereoPair[1]) - 1
            }

            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Faderbar: \(name)",
                kAudioAggregateDeviceUIDKey: Self.aggregateUIDPrefix + UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: outputDevice.uid,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [
                    [kAudioSubDeviceUIDKey: outputDevice.uid],
                ],
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapDriftCompensationKey: true,
                        kAudioSubTapUIDKey: description.uuid.uuidString,
                    ],
                ],
            ]
            try check(
                AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
                "Creating an aggregate device"
            )

            let state = state
            let playsThrough = mode == .control
            try check(
                AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) { _, input, _, output, _ in
                    ProcessTap.render(
                        input: input, output: output, state: state, layout: layout, playsThrough: playsThrough
                    )
                },
                "Creating an IO proc"
            )
        } catch {
            invalidate()
            throw error
        }
    }

    deinit {
        invalidate()
    }

    func start() throws {
        guard !isRunning, let ioProcID else { return }
        try check(AudioDeviceStart(aggregateID, ioProcID), "Starting audio IO")
        isRunning = true
    }

    func stop() {
        guard isRunning, let ioProcID else { return }
        AudioDeviceStop(aggregateID, ioProcID)
        isRunning = false
    }

    /// Stops IO and destroys the aggregate device and the tap. Safe to call more than once.
    func invalidate() {
        stop()
        if aggregateID != .unknown {
            if let ioProcID {
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = .unknown
        }
        ioProcID = nil
        if tapID != .unknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = .unknown
        }
    }

    // MARK: - Realtime

    /// Runs on the realtime audio thread: no allocation, no locks, nothing beyond plain
    /// arithmetic and pointer access. Whenever the buffers are not laid out as expected
    /// it outputs silence rather than guessing, so it can never play a foreign stream
    /// (such as a headset microphone) to the speakers.
    static func render(
        input: UnsafePointer<AudioBufferList>,
        output: UnsafeMutablePointer<AudioBufferList>,
        state: TapRealtimeState,
        layout: Layout,
        playsThrough: Bool
    ) {
        let sampleSize = MemoryLayout<Float32>.size
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        for buffer in outputs {
            if let data = buffer.mData {
                memset(data, 0, Int(buffer.mDataByteSize))
            }
        }

        // The tap's stream comes after any input streams of the output device
        // (for example a headset microphone), so it is read from the end of the list.
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let inLeft: UnsafePointer<Float32>
        let inRight: UnsafePointer<Float32>
        let inStride: Int
        var frames: Int
        if layout.tapIsInterleaved {
            guard inputs.count >= 1 else { return state.noteLayoutMismatch() }
            let last = inputs[inputs.count - 1]
            guard last.mNumberChannels == 2, let data = last.mData else { return state.noteLayoutMismatch() }
            let base = UnsafePointer(data.assumingMemoryBound(to: Float32.self))
            inLeft = base
            inRight = base + 1
            inStride = 2
            frames = Int(last.mDataByteSize) / (sampleSize * 2)
        } else {
            guard inputs.count >= 2 else { return state.noteLayoutMismatch() }
            let left = inputs[inputs.count - 2]
            let right = inputs[inputs.count - 1]
            guard left.mNumberChannels == 1, right.mNumberChannels == 1,
                  let leftData = left.mData, let rightData = right.mData
            else { return state.noteLayoutMismatch() }
            inLeft = UnsafePointer(leftData.assumingMemoryBound(to: Float32.self))
            inRight = UnsafePointer(rightData.assumingMemoryBound(to: Float32.self))
            inStride = 1
            frames = Int(min(left.mDataByteSize, right.mDataByteSize)) / sampleSize
        }

        // Find the output channels by walking the buffers in device channel order.
        // If the device's stereo pair is out of range, fall back to the first two.
        var outLeft: UnsafeMutablePointer<Float32>?
        var outRight: UnsafeMutablePointer<Float32>?
        var leftStride = 1
        var rightStride = 1
        if playsThrough {
            var wantedLeft = layout.leftChannel
            var wantedRight = layout.rightChannel
            var attempt = 0
            while attempt < 2 {
                var outFrames = frames
                var channelBase = 0
                outLeft = nil
                outRight = nil
                for buffer in outputs {
                    let channels = Int(buffer.mNumberChannels)
                    if channels > 0, let data = buffer.mData {
                        let samples = data.assumingMemoryBound(to: Float32.self)
                        let bufferFrames = Int(buffer.mDataByteSize) / (sampleSize * channels)
                        if wantedLeft >= channelBase, wantedLeft < channelBase + channels {
                            outLeft = samples + (wantedLeft - channelBase)
                            leftStride = channels
                            outFrames = min(outFrames, bufferFrames)
                        }
                        if wantedRight != wantedLeft, wantedRight >= channelBase, wantedRight < channelBase + channels {
                            outRight = samples + (wantedRight - channelBase)
                            rightStride = channels
                            outFrames = min(outFrames, bufferFrames)
                        }
                    }
                    channelBase += channels
                }
                if outLeft != nil {
                    frames = outFrames
                    break
                }
                wantedLeft = 0
                wantedRight = 1
                attempt += 1
            }
            guard outLeft != nil else { return state.noteLayoutMismatch() }
        }
        state.noteLayoutMatch()
        guard frames > 0 else { return }

        // Ramp the gain across the buffer so volume changes never click.
        var gain = state.currentGain
        let target = state.targetGain
        let step = (target - gain) / Float(frames)
        var peakLeft: Float = 0
        var peakRight: Float = 0

        for frame in 0..<frames {
            gain += step
            let left = inLeft[frame * inStride] * gain
            let right = inRight[frame * inStride] * gain
            peakLeft = max(peakLeft, abs(left))
            peakRight = max(peakRight, abs(right))
            if let outLeft {
                if let outRight {
                    outLeft[frame * leftStride] = left
                    outRight[frame * rightStride] = right
                } else {
                    outLeft[frame * leftStride] = (left + right) * 0.5
                }
            }
        }

        state.currentGain = target
        state.reportPeaks(left: peakLeft, right: peakRight)
    }
}
