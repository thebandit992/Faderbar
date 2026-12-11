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
    private let reductionBits = Atomic<UInt32>(Float(1).bitPattern)
    private let limitedFlag = Atomic<Bool>(false)
    private let callbacks = Atomic<Int>(0)
    private let holdFrames = Atomic<Int>(0)
    private let signalFrameCount = Atomic<Int>(0)

    /// How many times the audio callback has run. It stands still while IO is stopped
    /// or stalled, which is how the main thread notices a tap that is not playing.
    var callbackCount: Int { callbacks.load(ordering: .relaxed) }

    /// The number of frames that carried a signal, for the latency diagnostic. Only
    /// counted when the tap's layout asks for it.
    var signalFrames: Int { signalFrameCount.load(ordering: .relaxed) }

    /// Returns whether the limiter had to hold the level down since the last call.
    func takeLimited() -> Bool {
        limitedFlag.exchange(false, ordering: .relaxed)
    }

    @inline(__always)
    fileprivate func noteCallback() {
        callbacks.add(1, ordering: .relaxed)
    }

    @inline(__always)
    fileprivate func noteSignal(frames: Int) {
        signalFrameCount.add(frames, ordering: .relaxed)
    }

    @inline(__always)
    fileprivate func noteLimited() {
        limitedFlag.store(true, ordering: .relaxed)
    }

    /// The limiter's current gain reduction, 1 when idle. Written by the audio thread,
    /// and by the main thread only while IO is stopped.
    fileprivate var reduction: Float {
        get { Float(bitPattern: reductionBits.load(ordering: .relaxed)) }
        set { reductionBits.store(newValue.bitPattern, ordering: .relaxed) }
    }

    /// Frames left before the limiter starts to let go. Only touched by the audio thread.
    fileprivate var hold: Int {
        get { holdFrames.load(ordering: .relaxed) }
        set { holdFrames.store(newValue, ordering: .relaxed) }
    }

    /// How far the limiter is holding the level down right now, 1 when it is idle.
    var limiterReduction: Float { reduction }

    /// Starts the limiter where another tap's limiter left off, so that a tap which
    /// takes over a boosted app does not begin with a burst. Call before IO starts.
    func seedLimiter(_ reduction: Float) {
        self.reduction = min(max(reduction, 0), 1)
    }

    fileprivate func resetLimiter() {
        reduction = 1
        hold = 0
    }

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
        /// How fast the limiter lets go, per frame. The default is 150 ms at 48 kHz.
        var limiterRelease: Float = 0.000138879
        /// How many frames the limiter waits before it lets go: 30 ms, longer than half
        /// a cycle of the lowest audible tone, so steady bass is not clipped on every cycle.
        var limiterHold = 1440
        /// Count the frames that carry a signal. For the latency diagnostic only.
        var countsSignal = false
    }

    static let aggregateUIDPrefix = "app.faderbar.aggregate."

    /// The number of taps created since launch, for the diagnostics.
    static let creationCount = Atomic<Int>(0)
    /// The number of times a live tap was given a new process list.
    static let updateCount = Atomic<Int>(0)
    /// Set when updating a live tap turned out not to work on this system. Process
    /// changes then rebuild the tap, as they did before in-place updates existed.
    static let inPlaceUpdatesDisabled = Atomic<Bool>(false)

    let state = TapRealtimeState()
    let mode: Mode
    private(set) var processObjects: [AudioObjectID]
    let outputDeviceUID: String
    private(set) var isRunning = false
    /// The callback count when IO was last started, to tell whether IO has run since.
    private(set) var callbacksAtStart = 0
    /// The private aggregate device, for observing interruptions.
    private(set) var aggregateID = AudioObjectID.unknown

    private var tapID = AudioObjectID.unknown
    private let tapDescription: CATapDescription
    private var tapFormat = AudioStreamBasicDescription()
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
        name: String,
        countsSignal: Bool = false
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
        tapDescription = description

        try check(AudioHardwareCreateProcessTap(description, &tapID), "Creating a process tap")
        Self.creationCount.add(1, ordering: .relaxed)

        do {
            var layout = Layout()
            layout.countsSignal = countsSignal
            let sampleRate = (try? outputDevice.id.value(
                AudioObjectPropertyAddress(kAudioDevicePropertyNominalSampleRate), default: Float64(0)
            )) ?? 0
            layout.limiterRelease = Float(1 - exp(-1 / ((sampleRate > 0 ? sampleRate : 48_000) * 0.15)))
            layout.limiterHold = Int((sampleRate > 0 ? sampleRate : 48_000) * 0.03)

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
            tapFormat = format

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
            let fixedLayout = layout
            try check(
                AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) { _, input, _, output, _ in
                    ProcessTap.render(
                        input: input, output: output, state: state, layout: fixedLayout, playsThrough: playsThrough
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
        callbacksAtStart = state.callbackCount
        try check(AudioDeviceStart(aggregateID, ioProcID), "Starting audio IO")
        isRunning = true
    }

    func stop() {
        guard isRunning, let ioProcID else { return }
        AudioDeviceStop(aggregateID, ioProcID)
        isRunning = false
        // A reduction left over from before the pause would duck the next sound.
        state.resetLimiter()
    }

    /// Replaces the tapped processes without touching the aggregate device or audio IO,
    /// so a helper process that an app starts later is picked up without a gap.
    /// Throws when the system refuses; the caller then builds a new tap instead.
    func updateProcesses(_ objects: [AudioObjectID]) throws {
        guard tapID != .unknown, !objects.isEmpty, !Self.inPlaceUpdatesDisabled.load(ordering: .relaxed) else {
            throw CoreAudioError(status: kAudioHardwareIllegalOperationError, operation: "Updating a process tap")
        }
        let previous = tapDescription.processes
        tapDescription.processes = objects
        do {
            let tap = AudioHardwareTap(id: tapID)
            try tap.setDescription(tapDescription)
            // The audio callback captured the buffer layout when the tap was made, so
            // the format must still be the one that was validated then.
            let format = try tap.format
            guard format.mFormatID == tapFormat.mFormatID,
                  format.mFormatFlags == tapFormat.mFormatFlags,
                  format.mBitsPerChannel == tapFormat.mBitsPerChannel,
                  format.mChannelsPerFrame == tapFormat.mChannelsPerFrame,
                  format.mSampleRate == tapFormat.mSampleRate
            else {
                Self.inPlaceUpdatesDisabled.store(true, ordering: .relaxed)
                throw CoreAudioError(status: kAudioDeviceUnsupportedFormatError, operation: "Checking the updated tap")
            }
        } catch {
            tapDescription.processes = previous
            throw error
        }
        processObjects = objects
        Self.updateCount.add(1, ordering: .relaxed)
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
        state.noteCallback()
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

        if layout.countsSignal {
            var signal = 0
            for frame in 0..<frames where inLeft[frame * inStride] != 0 || inRight[frame * inStride] != 0 {
                signal += 1
            }
            state.noteSignal(frames: signal)
        }

        // Ramp the gain across the buffer so volume changes never click.
        var gain = state.currentGain
        let target = state.targetGain
        let step = (target - gain) / Float(frames)
        var peakLeft: Float = 0
        var peakRight: Float = 0

        // Above 100 % the samples can exceed full scale, so a limiter holds them down.
        // It only runs while an app is boosted or the limiter is still letting go;
        // otherwise the plain loop below is used and the audio is not touched.
        var reduction = playsThrough ? state.reduction : 1
        let limiting = playsThrough && (target > 1 || gain > 1 || reduction < 1)

        if limiting {
            let release = layout.limiterRelease
            let holdLength = layout.limiterHold
            let ceiling: Float = 1
            var hold = state.hold
            var didLimit = false
            var previousGain = gain
            for frame in 0..<frames {
                gain += step
                var left = inLeft[frame * inStride] * gain
                var right = inRight[frame * inStride] * gain
                // A sample that is not a number becomes silence, so that it can neither
                // reach the speakers nor keep the limiter from seeing the other channel.
                if !left.isFinite { left = 0 }
                if !right.isFinite { right = 0 }
                let peak = max(abs(left), abs(right))
                if reduction < 1 {
                    // The reduction was worked out for the previous gain. When the gain
                    // moves, move it the other way, or turning a boosted app down would
                    // duck the sound until the limiter has let go.
                    if step != 0, gain > 0, previousGain > 0 {
                        reduction = min(1, reduction * previousGain / gain)
                    }
                    if hold > 0 {
                        hold -= 1
                    } else {
                        reduction += (1 - reduction) * release
                        if reduction > 0.995 { reduction = 1 }
                    }
                }
                previousGain = gain
                if gain > 1 {
                    if peak * reduction > ceiling {
                        reduction = ceiling / peak
                        hold = holdLength
                        didLimit = true
                    } else if reduction < 1, peak * reduction >= ceiling * 0.98 {
                        hold = holdLength
                    }
                }
                if reduction < 1 {
                    left *= reduction
                    right *= reduction
                }
                if gain > 1 {
                    // Rounding can land a hair above the ceiling.
                    left = min(max(left, -ceiling), ceiling)
                    right = min(max(right, -ceiling), ceiling)
                }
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
            state.reduction = reduction
            state.hold = hold
            if didLimit {
                state.noteLimited()
            }
        } else {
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
        }

        state.currentGain = target
        state.reportPeaks(left: peakLeft, right: peakRight)
    }
}
