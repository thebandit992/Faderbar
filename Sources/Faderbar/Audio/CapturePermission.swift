import Foundation

/// The "System Audio Recording" privacy permission.
///
/// macOS offers no public API to query or request this permission, so both go through
/// the private TCC framework, looked up at runtime. If the lookup fails the status is
/// `.unknown`; the app then only takes control of an app's audio after a read-only tap
/// has delivered a real signal, so a missing permission can never silence an app.
enum CapturePermission {
    enum Status: String, Sendable {
        case authorized
        case denied
        case notDetermined
        case unknown
    }

    private static var service: CFString { "kTCCServiceAudioCapture" as CFString }

    private typealias PreflightFunction = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFunction = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private nonisolated(unsafe) static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    static var status: Status {
        guard let handle, let symbol = dlsym(handle, "TCCAccessPreflight") else { return .unknown }
        let preflight = unsafeBitCast(symbol, to: PreflightFunction.self)
        switch preflight(service, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .notDetermined
        }
    }

    /// Asks the system to show the permission prompt.
    /// The completion handler runs on an arbitrary queue.
    static func request(completion: @escaping @Sendable (Bool) -> Void) {
        guard let handle, let symbol = dlsym(handle, "TCCAccessRequest") else {
            completion(false)
            return
        }
        let request = unsafeBitCast(symbol, to: RequestFunction.self)
        request(service, nil) { granted in
            completion(granted)
        }
    }
}
