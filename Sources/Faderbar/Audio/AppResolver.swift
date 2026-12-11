import AppKit
import CoreAudio
import Darwin

/// Maps an audio process to the app the user would recognise as its owner.
///
/// Browsers and many other apps play audio from helper processes ("Safari Graphics and
/// Media", "Google Chrome Helper"). The mixer should show one row for Safari, not one
/// for each helper, so every process is traced back to its owning app.
@MainActor
enum AppResolver {
    struct Owner {
        let id: String
        let name: String
        let icon: NSImage
    }

    private struct Key: Hashable {
        let objectID: AudioObjectID
        let pid: pid_t
    }

    private static var cache: [Key: Owner] = [:]

    static func owner(of process: HALProcess) -> Owner {
        let key = Key(objectID: process.objectID, pid: process.pid)
        if let cached = cache[key] {
            return cached
        }
        let owner = resolve(process)
        cache[key] = owner
        return owner
    }

    /// Drops cached owners of processes that are gone.
    static func forget(notIn alive: [HALProcess]) {
        let keys = Set(alive.map { Key(objectID: $0.objectID, pid: $0.pid) })
        cache = cache.filter { keys.contains($0.key) }
    }

    /// Drops the cached owner of one process, so it is worked out again next time.
    static func forget(_ process: HALProcess) {
        cache[Key(objectID: process.objectID, pid: process.pid)] = nil
    }

    private static func resolve(_ process: HALProcess) -> Owner {
        // 1. A regular (Dock) app in the process's own ancestry. This comes first
        //    because responsibility is inherited when one app launches another, which
        //    would file the launched app under its launcher.
        var ancestry: [pid_t] = []
        var current: pid_t? = process.pid
        while let pid = current, pid > 1, ancestry.count < 16, !ancestry.contains(pid) {
            ancestry.append(pid)
            current = parentPID(of: pid)
        }
        for pid in ancestry {
            if let app = NSRunningApplication(processIdentifier: pid),
               app.activationPolicy == .regular,
               let url = app.bundleURL, url.pathExtension == "app", !isNested(url),
               let owner = owner(forAppAt: url, runningApp: app) {
                return owner
            }
        }

        // 2. Walk from the process the system holds responsible, then from the process
        //    itself, up through their ancestors. The first one that is an app, or that
        //    lives inside an app bundle, is the owner.
        var candidates: [pid_t] = []
        if let responsible = responsiblePID(for: process.pid) {
            var current: pid_t? = responsible
            while let pid = current, pid > 1, candidates.count < 16, !candidates.contains(pid) {
                candidates.append(pid)
                current = parentPID(of: pid)
            }
        }
        for pid in ancestry where !candidates.contains(pid) {
            candidates.append(pid)
        }
        for pid in candidates {
            let app = NSRunningApplication(processIdentifier: pid)
            let bundleURL = app?.bundleURL.flatMap { $0.pathExtension == "app" ? $0 : nil }
            // A helper app nested inside another app is folded into the outermost
            // bundle below, so that it resolves the same way as sibling helpers the
            // system does not list as apps. A regular app keeps its identity even when
            // nested (Simulator inside Xcode).
            if let app, let bundleURL, !isNested(bundleURL) || app.activationPolicy == .regular,
               let owner = owner(forAppAt: bundleURL, runningApp: app) {
                return owner
            }
            let path = bundleURL.map { $0.path + "/" } ?? executablePath(of: pid)
            if let path, let range = path.range(of: ".app/") {
                let appURL = URL(fileURLWithPath: String(path[..<range.lowerBound]) + ".app")
                let running = NSWorkspace.shared.runningApplications.first {
                    $0.bundleURL?.standardizedFileURL == appURL.standardizedFileURL
                }
                if let owner = owner(forAppAt: appURL, runningApp: running) {
                    return owner
                }
            }
        }

        // 3. A plain process such as a command-line tool or a system service.
        let path = executablePath(of: process.pid)
        let processName = path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Process \(process.pid)"
        if let service = systemServices[processName] {
            let icon: NSImage
            if let appPath = service.appPath, FileManager.default.fileExists(atPath: appPath) {
                icon = NSWorkspace.shared.icon(forFile: appPath)
            } else {
                icon = NSImage(systemSymbolName: "speaker.wave.2.circle.fill", accessibilityDescription: nil)
                    ?? NSWorkspace.shared.icon(for: .unixExecutable)
            }
            return Owner(id: service.id, name: service.name, icon: icon)
        }
        let icon = path.map { NSWorkspace.shared.icon(forFile: $0) } ?? NSWorkspace.shared.icon(for: .unixExecutable)
        return Owner(id: process.bundleID ?? "process:\(processName)", name: processName, icon: icon)
    }

    /// True for an app bundle that sits inside another app bundle.
    private static func isNested(_ url: URL) -> Bool {
        url.deletingLastPathComponent().path.contains(".app/")
    }

    private static func owner(forAppAt url: URL, runningApp: NSRunningApplication?) -> Owner? {
        let bundle = Bundle(url: url)
        guard let id = runningApp?.bundleIdentifier ?? bundle?.bundleIdentifier else { return nil }
        let name = runningApp?.localizedName
            ?? FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        let icon = runningApp?.icon ?? NSWorkspace.shared.icon(forFile: url.path)
        return Owner(id: id, name: name, icon: icon)
    }

    private struct SystemService {
        let id: String
        let name: String
        /// An app whose icon represents the service, if there is one.
        let appPath: String?
    }

    /// System services that play audio on behalf of macOS itself, by executable name.
    /// Services that share an id are shown as one row.
    private static let systemServices: [String: SystemService] = [
        "systemsoundserverd": SystemService(
            id: "service:system-sounds", name: String(localized: "System Sounds"), appPath: nil
        ),
        "corespeechd": SystemService(
            id: "com.apple.Siri", name: "Siri", appPath: "/System/Library/CoreServices/Siri.app"
        ),
        "avconferenced": SystemService(
            id: "com.apple.FaceTime", name: "FaceTime", appPath: "/System/Applications/FaceTime.app"
        ),
        "callservicesd": SystemService(
            id: "service:phone-calls", name: String(localized: "Phone Calls"), appPath: "/System/Applications/Phone.app"
        ),
    ]

    // MARK: - Process lookups

    private typealias ResponsibilityFunction = @convention(c) (pid_t) -> pid_t

    /// `responsibility_get_pid_responsible_for_pid` is the call the system itself uses to
    /// attribute helper processes to apps (it is what Activity Monitor and the privacy
    /// prompts rely on). It is not in the public headers, so it is looked up at runtime
    /// and the resolver falls back to public APIs if it is missing.
    private static let responsibility: ResponsibilityFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        return unsafeBitCast(symbol, to: ResponsibilityFunction.self)
    }()

    private static func responsiblePID(for pid: pid_t) -> pid_t? {
        guard let responsibility else { return nil }
        let result = responsibility(pid)
        return result > 0 ? result : nil
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    private static func executablePath(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer[..<Int(length)], as: UTF8.self)
    }
}
