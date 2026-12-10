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

        let reference = measure(mode: .monitor, gain: 1)
        sleep(1)
        let attenuated = measure(mode: .control, gain: 0.25)
        var passed = false
        if let reference, let attenuated, reference > 0.001 {
            let ratio = attenuated / reference
            log("ratio=\(ratio) (expected 0.25)")
            passed = abs(ratio - 0.25) < 0.08
            log(passed ? "PASS" : "FAIL ratio out of range")
        } else {
            log("FAIL no signal captured (is the audio capture permission granted?)")
        }
        exit(passed ? 0 : 1)
    }
}
