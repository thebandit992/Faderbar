import CoreAudio
import Foundation

/// Developer diagnostics, run with `Faderbar --selftest <log file>`.
///
/// Plays a system sound with `afplay`, taps it and logs the measured peak level,
/// first unchanged and then attenuated. Proves the audio path end to end.
enum SelfTest {
    static func run(logPath: String) -> Never {
        var lines: [String] = []
        func log(_ line: String) {
            lines.append(line)
            try? lines.joined(separator: "\n").appending("\n").write(toFile: logPath, atomically: true, encoding: .utf8)
        }

        log("capture permission: \(CapturePermission.status)")
        if CapturePermission.status == .notDetermined {
            // The same request the "Allow Access…" button makes.
            log("requesting permission, answer the system prompt …")
            let answered = DispatchSemaphore(value: 0)
            CapturePermission.request { _ in answered.signal() }
            _ = answered.wait(timeout: .now() + 120)
            log("capture permission after request: \(CapturePermission.status)")
        }
        guard CapturePermission.status != .denied, CapturePermission.status != .notDetermined else {
            log("FAIL permission not granted. Allow it under System Settings › Privacy & Security › Screen & System Audio Recording, then run again.")
            exit(1)
        }
        guard let device = OutputDevice.systemDefault() else {
            log("FAIL no default output device")
            exit(1)
        }
        log("output device: \(device.name) [\(device.uid)]")

        func measure(mode: ProcessTap.Mode, gain: Float) -> Float? {
            let player = Process()
            player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            player.arguments = ["-v", "0.2", "/System/Library/Sounds/Submarine.aiff"]
            do { try player.run() } catch {
                log("FAIL could not start afplay: \(error)")
                return nil
            }
            defer { player.terminate() }

            var object: HALProcess?
            for _ in 0..<50 where object == nil {
                usleep(20_000)
                object = HALProcess.all().first { $0.pid == player.processIdentifier }
            }
            guard let object else {
                log("FAIL afplay never registered with the audio system")
                return nil
            }
            do {
                let tap = try ProcessTap(
                    processObjects: [object.objectID], outputDevice: device,
                    mode: mode, gain: gain, name: "Self Test"
                )
                try tap.start()
                var peak: Float = 0
                for _ in 0..<12 {
                    usleep(50_000)
                    let peaks = tap.state.takePeaks()
                    peak = max(peak, peaks.left, peaks.right)
                }
                tap.invalidate()
                log("mode=\(mode) gain=\(gain) peak=\(peak)")
                return peak
            } catch {
                log("FAIL \(error)")
                return nil
            }
        }

        /// Adds a second process to a tap that is already running and reports whether
        /// its sound arrives through the tap. This is what happens when an app with a
        /// custom volume starts a helper process. Returns nil when the system refuses.
        func updatesInPlace() -> Bool? {
            func play(volume: String) -> (Process, HALProcess)? {
                let player = Process()
                player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
                player.arguments = ["-v", volume, "/System/Library/Sounds/Submarine.aiff"]
                guard (try? player.run()) != nil else { return nil }
                for _ in 0..<50 {
                    usleep(20_000)
                    if let object = HALProcess.all().first(where: { $0.pid == player.processIdentifier }) {
                        return (player, object)
                    }
                }
                player.terminate()
                return nil
            }
            // The first player is silent, so any signal afterwards is the second one's.
            guard let (firstPlayer, first) = play(volume: "0") else {
                log("in-place update: could not start afplay")
                return false
            }
            defer { firstPlayer.terminate() }
            do {
                let tap = try ProcessTap(
                    processObjects: [first.objectID], outputDevice: device,
                    mode: .control, gain: 0.25, name: "Self Test"
                )
                defer { tap.invalidate() }
                try tap.start()
                usleep(150_000)
                let before = tap.state.takePeaks()
                guard let (secondPlayer, second) = play(volume: "0.2") else {
                    log("in-place update: could not start the second afplay")
                    return false
                }
                defer { secondPlayer.terminate() }
                do {
                    try tap.updateProcesses([first.objectID, second.objectID])
                } catch {
                    log("in-place update: refused (\(error))")
                    return nil
                }
                let callbacks = tap.state.callbackCount
                _ = tap.state.takePeaks()
                usleep(300_000)
                let advanced = tap.state.callbackCount - callbacks
                let peaks = tap.state.takePeaks()
                let alive = ((try? tap.aggregateID.value(
                    AudioObjectPropertyAddress(kAudioDevicePropertyDeviceIsAlive), default: UInt32(0)
                )) ?? 0) != 0
                log("in-place update: silentBefore=\(max(before.left, before.right)) callbacks=\(advanced) peak=\(max(peaks.left, peaks.right)) mismatches=\(tap.state.consecutiveLayoutMismatches) alive=\(alive) tapsCreated=\(ProcessTap.creationCount.load(ordering: .relaxed))")
                return advanced >= 2 && alive && tap.state.consecutiveLayoutMismatches == 0
                    && max(before.left, before.right) < 0.0005 && max(peaks.left, peaks.right) > 0.001
            } catch {
                log("in-place update: \(error)")
                return false
            }
        }

        let reference = measure(mode: .monitor, gain: 1)
        sleep(1)
        let attenuated = measure(mode: .control, gain: 0.25)
        sleep(1)
        let boosted = measure(mode: .control, gain: 2)
        sleep(1)
        var passed = false
        if let reference, let attenuated, let boosted, reference > 0.001 {
            let ratio = attenuated / reference
            log("ratio=\(ratio) (expected 0.25)")
            let boostRatio = boosted / reference
            log("boost ratio=\(boostRatio) (expected 2)")
            passed = abs(ratio - 0.25) < 0.08 && abs(boostRatio - 2) < 0.64
            if !passed {
                log("FAIL ratio out of range")
            }
        } else {
            log("FAIL no signal captured (is the audio capture permission granted?)")
        }
        // Not part of the verdict: when the system refuses, the app rebuilds the tap.
        switch updatesInPlace() {
        case true?: log("in-place update: works")
        case false?: log("in-place update: inconclusive, see the values above")
        case nil: log("in-place update: not available, taps are rebuilt instead")
        }
        if passed {
            log("PASS")
        }
        exit(passed ? 0 : 1)
    }
}
