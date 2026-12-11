import AVFAudio
import CoreAudio
import Foundation
import Synchronization

/// Developer diagnostics, run with `Faderbar --latencytest <log file>`.
///
/// Measures how much of a sound's start is lost when an app with a custom volume
/// begins to play after a pause. A helper process plays short, quiet tones of a known
/// length; the tap counts the frames that arrive. Three ways of running the tap are
/// compared:
///
/// - `warm`: audio IO never stops. Nothing can be lost; this calibrates the count.
/// - `cold`: IO is stopped while the helper is silent and started when the helper
///   reports that it is playing. This is what Faderbar does after a long pause.
/// - `armed`: IO is stopped and started again right away, while the helper is still
///   silent, so that the system can start it together with the next sound.
@MainActor
enum LatencyTest {
    private static let idleSeconds = 2.5
    private static let burstMilliseconds = 400
    private static let bursts = 6

    static func run(logPath: String) -> Never {
        Task { @MainActor in
            var lines: [String] = []
            @MainActor func log(_ line: String) {
                lines.append(line)
                try? lines.joined(separator: "\n").appending("\n").write(toFile: logPath, atomically: true, encoding: .utf8)
            }
            let permission = CapturePermission.status
            guard permission != .denied, permission != .notDetermined else {
                log("FAIL permission not granted (\(permission)). Allow it under System Settings › Privacy & Security › Screen & System Audio Recording, then run again.")
                exit(1)
            }
            guard let device = OutputDevice.systemDefault() else {
                log("FAIL no default output device")
                exit(1)
            }
            let rate = (try? device.id.value(
                AudioObjectPropertyAddress(kAudioDevicePropertyNominalSampleRate), default: Float64(0)
            )) ?? 0
            log("output device: \(device.name), \(Int(rate)) Hz")
            let emitted = Int(Double(burstMilliseconds) / 1000 * rate)

            var medians: [String: Double] = [:]
            var failed = false
            for scenario in ["warm", "cold", "armed"] {
                if let lost = await measure(scenario, device: device, rate: rate, emitted: emitted, log: log), !lost.isEmpty {
                    let sorted = lost.sorted()
                    medians[scenario] = sorted[sorted.count / 2]
                    log("\(scenario): median lost \(format(sorted[sorted.count / 2])) ms, worst \(format(sorted.last ?? 0)) ms")
                } else {
                    log("\(scenario): no result")
                    failed = true
                    if scenario == "warm" {
                        // Without the calibration run the other numbers mean nothing.
                        break
                    }
                }
            }
            if let warm = medians["warm"] {
                for scenario in ["cold", "armed"] {
                    if let value = medians[scenario] {
                        log("\(scenario) minus warm: \(format(value - warm)) ms")
                    }
                }
            }
            log(failed ? "FAIL" : "DONE")
            exit(failed ? 1 : 0)
        }
        dispatchMain()
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    private static func isPlaying(_ objectID: AudioObjectID) -> Bool {
        ((try? objectID.value(
            AudioObjectPropertyAddress(kAudioProcessPropertyIsRunningOutput), default: UInt32(0)
        )) ?? 0) != 0
    }

    /// Runs one scenario and returns the lost milliseconds of every tone after the first.
    private static func measure(
        _ scenario: String, device: OutputDevice, rate: Double, emitted: Int, log: @escaping @MainActor (String) -> Void
    ) async -> [Double]? {
        guard let executable = Bundle.main.executableURL else { return nil }
        let helper = Process()
        helper.executableURL = executable
        helper.arguments = ["--tone-helper", "\(idleSeconds)", "\(burstMilliseconds)", "\(bursts)"]
        do { try helper.run() } catch {
            log("FAIL could not start the tone helper: \(error)")
            return nil
        }
        defer { helper.terminate() }

        var object: HALProcess?
        for _ in 0..<100 where object == nil {
            try? await Task.sleep(for: .milliseconds(20))
            object = HALProcess.all().first { $0.pid == helper.processIdentifier }
        }
        guard let object else {
            log("FAIL the tone helper never registered with the audio system")
            return nil
        }
        let objectID = object.objectID

        let tap: ProcessTap
        do {
            tap = try ProcessTap(
                processObjects: [objectID], outputDevice: device, mode: .control,
                gain: 0.25, name: "Latency Test", countsSignal: true
            )
        } catch {
            log("FAIL \(error)")
            return nil
        }
        defer { tap.invalidate() }

        let clock = ContinuousClock()
        @discardableResult
        func timedStart(_ label: String) -> Bool {
            let before = clock.now
            do {
                try tap.start()
                let milliseconds = (clock.now - before) / .milliseconds(1)
                log("  \(label): start took \(format(milliseconds)) ms")
                return true
            } catch {
                log("  \(label): start failed: \(error)")
                return false
            }
        }

        var listeners: [PropertyListener] = []
        var notifications: [String] = []
        switch scenario {
        case "warm":
            guard timedStart("warm") else { return nil }
        case "armed":
            log("  arming while the helper is silent …")
            guard timedStart("armed") else { return nil }
        default:
            // The way the app does it: start when the process says it is playing.
            for (name, selector) in [("output", kAudioProcessPropertyIsRunningOutput), ("running", kAudioProcessPropertyIsRunning)] {
                if let listener = PropertyListener(objectID, AudioObjectPropertyAddress(selector), handler: {
                    notifications.append(name)
                    let running = ((try? objectID.value(AudioObjectPropertyAddress(selector), default: UInt32(0))) ?? 0) != 0
                    if running, !tap.isRunning {
                        timedStart("cold, on '\(name)'")
                    }
                }) {
                    listeners.append(listener)
                }
            }
        }

        var lost: [Double] = []
        for burst in 0..<bursts {
            let signalBefore = tap.state.signalFrames
            let callbacksBefore = tap.state.callbackCount
            var waited = 0
            while !isPlaying(objectID), waited < 5000 {
                try? await Task.sleep(for: .milliseconds(2))
                waited += 1
            }
            guard waited < 5000, helper.isRunning else {
                log("  FAIL the tone helper did not play")
                return nil
            }
            let idleCallbacks = tap.state.callbackCount - callbacksBefore
            while isPlaying(objectID) {
                try? await Task.sleep(for: .milliseconds(2))
            }
            try? await Task.sleep(for: .milliseconds(300))
            let received = tap.state.signalFrames - signalBefore
            let lostMilliseconds = Double(emitted - received) / rate * 1000
            if scenario == "warm", received == 0 {
                log("  FAIL no audio captured. The audio permission is probably missing.")
                return nil
            }
            log("  \(scenario) tone \(burst + 1): received \(received) of \(emitted) frames, lost \(format(lostMilliseconds)) ms, callbacks while silent: \(idleCallbacks)")
            // The first tone also pays for the helper's own start-up, so leave it out.
            if burst > 0 {
                lost.append(lostMilliseconds)
            }
            switch scenario {
            case "cold":
                tap.stop()
            case "armed":
                tap.stop()
                guard timedStart("re-armed") else { return nil }
            default:
                break
            }
        }
        if scenario == "cold", listeners.isEmpty {
            log("  FAIL could not watch the helper")
            return nil
        }
        if scenario == "cold" {
            log("  notifications seen: \(notifications.joined(separator: ", "))")
        }
        _ = listeners
        return lost
    }
}

/// The sound source for `LatencyTest`, run with
/// `Faderbar --tone-helper <idle seconds> <tone milliseconds> <count>`.
/// It stays silent, then plays a quiet tone of exactly the given length, and repeats.
enum ToneHelper {
    static func run(idleSeconds: Double, burstMilliseconds: Int, bursts: Int) -> Never {
        let engine = AVAudioEngine()
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard rate > 0, let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            exit(1)
        }
        let remaining = Atomic<Int>(0)
        let position = Atomic<Int>(0)
        let step = 2 * Double.pi * 440 / rate
        let source = AVAudioSourceNode { _, _, frameCount, bufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            var left = remaining.load(ordering: .relaxed)
            var index = position.load(ordering: .relaxed)
            for frame in 0..<Int(frameCount) {
                var sample: Float = 0
                if left > 0 {
                    // The offset keeps every sample of the tone away from exactly zero.
                    sample = Float(0.05 * sin(Double(index) * step + 0.5)) + 0.0005
                    left -= 1
                    index += 1
                }
                for buffer in buffers {
                    buffer.mData?.assumingMemoryBound(to: Float.self)[frame] = sample
                }
            }
            remaining.store(left, ordering: .relaxed)
            position.store(index, ordering: .relaxed)
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        engine.prepare()

        for _ in 0..<bursts {
            Thread.sleep(forTimeInterval: idleSeconds)
            remaining.store(Int(Double(burstMilliseconds) / 1000 * rate), ordering: .relaxed)
            position.store(0, ordering: .relaxed)
            do { try engine.start() } catch { exit(1) }
            Thread.sleep(forTimeInterval: Double(burstMilliseconds) / 1000 + 0.35)
            engine.stop()
        }
        Thread.sleep(forTimeInterval: 1)
        exit(0)
    }
}
