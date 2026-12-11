import AppKit
import SwiftUI

@main
enum Main {
    static func main() {
        let arguments = CommandLine.arguments
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag) else { return nil }
            guard arguments.count > index + 1 else {
                FileHandle.standardError.write(Data("usage: Faderbar \(flag) <file>\n".utf8))
                exit(64)
            }
            return arguments[index + 1]
        }
        if let path = value(after: "--selftest") {
            SelfTest.run(logPath: path)
        }
        if let index = arguments.firstIndex(of: "--tone-helper") {
            guard arguments.count > index + 3, let idle = Double(arguments[index + 1]),
                  let milliseconds = Int(arguments[index + 2]), let count = Int(arguments[index + 3]),
                  idle.isFinite, (0...3600).contains(idle), (1...60_000).contains(milliseconds), (0...1000).contains(count)
            else {
                FileHandle.standardError.write(Data("usage: Faderbar --tone-helper <idle seconds> <tone milliseconds> <count>\n".utf8))
                exit(64)
            }
            ToneHelper.run(idleSeconds: idle, burstMilliseconds: milliseconds, bursts: count)
        }
        if let path = value(after: "--latencytest") {
            MainActor.assumeIsolated { LatencyTest.run(logPath: path) }
        }
        if let path = value(after: "--demo") {
            MainActor.assumeIsolated { Demo.run(directory: path) }
        }
        if let path = value(after: "--snapshot") {
            MainActor.assumeIsolated { Snapshot.run(path: path) }
        }

        // Two copies would each tap the same apps and play them twice.
        if let bundleID = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
               .contains(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) {
            exit(0)
        }
        FaderbarApp.main()
    }
}

struct FaderbarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var store = MixerStore()

    var body: some Scene {
        MenuBarExtra("Faderbar", systemImage: "slider.vertical.3") {
            MixerView()
                .environment(store)
                .background(PresentationObserver { store.isPresented = $0 })
                .onAppear { delegate.store = store }
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var store: MixerStore?

    func applicationWillTerminate(_ notification: Notification) {
        store?.shutDown()
    }
}

/// Reports whether the window that hosts a view is actually on screen.
///
/// `onAppear` and `onDisappear` are not reliable inside a menu bar window, because the
/// system keeps the view alive while the window is closed. The window's occlusion state
/// is, and it also turns the level meters off while the display is asleep.
struct PresentationObserver: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onChange = onChange
    }

    final class ObserverView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else {
                onChange?(false)
                return
            }
            let names = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didBecomeKeyNotification,
                NSWindow.willCloseNotification,
            ]
            observers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] notification in
                    let closing = notification.name == NSWindow.willCloseNotification
                    MainActor.assumeIsolated { self?.report(closing: closing) }
                }
            }
            report(closing: false)
        }

        private func report(closing: Bool) {
            guard let window else { return }
            onChange?(!closing && window.isVisible && window.occlusionState.contains(.visible))
        }
    }
}
