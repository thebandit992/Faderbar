import AppKit
import SwiftUI
import Synchronization

/// Developer diagnostics, run with `Faderbar --snapshot <png file>`.
///
/// Renders the mixer into an image without going through the menu bar, so the layout
/// can be checked from a script or in CI.
@MainActor
enum Snapshot {
    static func run(path: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        // A throwaway store: it never reads or writes the user's saved volumes.
        let store = MixerStore(
            persistsSettings: false,
            permissionOverride: CommandLine.arguments.contains("--assume-authorized") ? .authorized : nil,
            allowsBoost: CommandLine.arguments.contains("--allow-boost") ? true : nil
        )
        let host = NSHostingView(
            rootView: MixerView()
                .environment(store)
                .background(Color(nsColor: .windowBackgroundColor))
        )
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 320, height: 400),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = host
        window.orderFrontRegardless()
        store.isPresented = true

        // `--set-volume <app id> <0…1>` (up to 2 with `--allow-boost`) exercises the full volume control path.
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--set-volume"), arguments.count > index + 2,
           let volume = Float(arguments[index + 2]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                if let app = store.apps.first(where: { $0.id == arguments[index + 1] }) {
                    store.setVolume(volume, for: app)
                }
            }
        }

        // `--wait <seconds>` keeps the store running longer before the snapshot is taken.
        var wait = 2.0
        if let index = arguments.firstIndex(of: "--wait"), arguments.count > index + 1,
           let seconds = Double(arguments[index + 1]) {
            wait = seconds
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            window.setContentSize(size)
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    try? bitmap.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: path))
                }
                let summary = store.apps.map {
                    "\($0.name) [\($0.id)] playing=\($0.isPlaying) volume=\($0.volume) tap=\($0.tap.map { "\($0.mode)" } ?? "none") level=\($0.level)"
                }
                try? (["permission=\(store.permission) tapsCreated=\(ProcessTap.creationCount.load(ordering: .relaxed)) tapsUpdated=\(ProcessTap.updateCount.load(ordering: .relaxed))"] + summary).joined(separator: "\n")
                    .write(toFile: path + ".txt", atomically: true, encoding: .utf8)
                store.shutDown()
                exit(0)
            }
        }
        app.run()
    }
}
