import AppKit
import CoreAudio
import SwiftUI

/// Renders the frames of the README demo, run with `Faderbar --demo <directory>`.
///
/// The mixer is drawn off screen with staged apps and devices and is not connected
/// to Core Audio, so the result is the same on every Mac. `Scripts/make-demo.sh`
/// turns the frames into `docs/demo-light.gif` and `docs/demo-dark.gif`.
/// Pass `--dark` for the dark appearance.
@MainActor
enum Demo {
    private static let framesPerSecond = 25.0
    private static let duration = 9.0

    static func run(directory: String) {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let dark = CommandLine.arguments.contains("--dark")
        application.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)

        func app(_ name: String, _ path: String) -> MixerApp {
            // Safari's usual path is a link, and the icon of a link carries an alias badge.
            let icon = NSWorkspace.shared.icon(forFile: URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
            return MixerApp(owner: AppResolver.Owner(id: name, name: name, icon: icon), volume: 1, isMuted: false)
        }
        let music = app("Music", "/System/Applications/Music.app")
        let safari = app("Safari", "/Applications/Safari.app")
        let faceTime = app("FaceTime", "/System/Applications/FaceTime.app")
        let apps = [faceTime, music, safari]
        apps.forEach { $0.isPlaying = true }
        let devices = [
            OutputDevice(demoID: 9001, name: "MacBook Pro Speakers", transportType: kAudioDeviceTransportTypeBuiltIn),
            OutputDevice(demoID: 9002, name: "AirPods Pro", transportType: kAudioDeviceTransportTypeBluetooth),
            OutputDevice(demoID: 9003, name: "Studio Display Speakers", transportType: kAudioDeviceTransportTypeThunderbolt),
        ]
        let store = MixerStore(demoApps: apps, devices: devices)

        // The page background of github.com, so the shadow blends in.
        let page = dark
            ? Color(red: 13 / 255, green: 17 / 255, blue: 23 / 255)
            : Color.white
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let host = NSHostingView(
            rootView: MixerView()
                .environment(store)
                .background(Color(nsColor: .windowBackgroundColor))
                .clipShape(shape)
                .overlay(shape.strokeBorder(.primary.opacity(dark ? 0.22 : 0.12), lineWidth: 0.5))
                .shadow(color: .black.opacity(dark ? 0.5 : 0.22), radius: 18, y: 8)
                .padding(.horizontal, 36)
                .padding(.top, 26)
                .padding(.bottom, 44)
                .background(page)
        )
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 392, height: 500),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.appearance = application.appearance
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        window.setContentSize(size)
        host.frame = NSRect(origin: .zero, size: size)

        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let frameCount = Int(duration * framesPerSecond)

        /// A smooth step from 0 to 1 between `start` and `end` seconds.
        func ease(_ time: Double, _ start: Double, _ end: Double) -> Float {
            let x = min(max((time - start) / (end - start), 0), 1)
            return Float(x * x * (3 - 2 * x))
        }
        /// A lively but repeatable signal level around `base`; it loops with the demo.
        func signal(_ time: Double, _ base: Double, _ seed: Double) -> Float {
            let phase = 2 * Double.pi * time / duration
            let wobble = 0.16 * sin(phase * 7 + seed) + 0.10 * sin(phase * 13 + seed * 2.3) + 0.06 * sin(phase * 29 + seed * 4.1)
            return Float(min(max(base + wobble, 0.05), 1))
        }

        func render(_ frame: Int) {
            guard frame < frameCount else {
                exit(0)
            }
            let time = Double(frame) / framesPerSecond

            // Turn Music down, mute Safari, switch to the AirPods, then undo it all so
            // the animation loops.
            let musicVolume = 1 - 0.7 * ease(time, 0.9, 2.1) + 0.7 * ease(time, 7.3, 8.4)
            if abs(music.volume - musicVolume) > 0.0001 {
                store.setVolume(musicVolume, for: music)
            }
            let safariMuted = time >= 3.0 && time < 6.6
            if safari.isMuted != safariMuted {
                store.toggleMute(for: safari)
            }
            let device = time >= 4.6 && time < 6.9 ? devices[1] : devices[0]
            if store.currentDevice != device {
                store.select(device)
            }
            faceTime.level = signal(time, 0.55, 0.4) * faceTime.gain
            music.level = signal(time, 0.68, 1.7) * music.gain
            safari.level = signal(time, 0.5, 3.1) * safari.gain

            // Give SwiftUI one turn of the run loop to draw the new state.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                host.layoutSubtreeIfNeeded()
                if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let name = String(format: "frame-%04d.png", frame)
                    try? bitmap.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
                }
                render(frame + 1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { render(0) }
        application.run()
    }
}
