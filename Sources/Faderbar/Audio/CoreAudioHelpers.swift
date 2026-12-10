import CoreAudio
import Foundation
import Synchronization

/// An error returned by a Core Audio call, with the operation that failed.
struct CoreAudioError: Error, CustomStringConvertible {
    let status: OSStatus
    let operation: String

    var description: String {
        "\(operation) failed (\(status.fourCharacterCode))"
    }
}

extension OSStatus {
    /// Renders the status as a four-character code when it is printable, otherwise as a number.
    var fourCharacterCode: String {
        let bytes = withUnsafeBytes(of: UInt32(bitPattern: self).bigEndian) { Array($0) }
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
            return "'" + String(decoding: bytes, as: UTF8.self) + "'"
        }
        return String(self)
    }
}

func check(_ status: OSStatus, _ operation: @autoclosure () -> String) throws {
    guard status == noErr else {
        throw CoreAudioError(status: status, operation: operation())
    }
}

extension AudioObjectPropertyAddress {
    init(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) {
        self.init(mSelector: selector, mScope: scope, mElement: element)
    }
}

extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let unknown = AudioObjectID(kAudioObjectUnknown)

    func has(_ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        return AudioObjectHasProperty(self, &address)
    }

    func isSettable(_ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(self, &address, &settable) == noErr && settable.boolValue
    }

    /// Reads a fixed-size plain value (integers, floats, C structs).
    func value<T>(_ address: AudioObjectPropertyAddress, default initial: T) throws -> T {
        var address = address
        var size = UInt32(MemoryLayout<T>.size)
        var value = initial
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, $0)
        }
        try check(status, "Reading property \(OSStatus(bitPattern: address.mSelector).fourCharacterCode)")
        return value
    }

    /// Reads a variable-length array of plain values.
    func array<T>(_ address: AudioObjectPropertyAddress, of type: T.Type) throws -> [T] {
        var address = address
        var size: UInt32 = 0
        try check(
            AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size),
            "Sizing property \(OSStatus(bitPattern: address.mSelector).fourCharacterCode)"
        )
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }
        return try [T](unsafeUninitializedCapacity: count) { buffer, initialized in
            let status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, buffer.baseAddress!)
            try check(status, "Reading property \(OSStatus(bitPattern: address.mSelector).fourCharacterCode)")
            initialized = Int(size) / MemoryLayout<T>.stride
        }
    }

    func string(_ address: AudioObjectPropertyAddress) throws -> String {
        var address = address
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, $0)
        }
        try check(status, "Reading property \(OSStatus(bitPattern: address.mSelector).fourCharacterCode)")
        return (value?.takeRetainedValue() as String?) ?? ""
    }

    func set<T>(_ address: AudioObjectPropertyAddress, to value: T) throws {
        var address = address
        var value = value
        let status = withUnsafePointer(to: &value) {
            AudioObjectSetPropertyData(self, &address, 0, nil, UInt32(MemoryLayout<T>.size), $0)
        }
        try check(status, "Writing property \(OSStatus(bitPattern: address.mSelector).fourCharacterCode)")
    }
}

/// Observes one property of an audio object and calls back on the main actor.
///
/// The listener is registered with a C function rather than a block. Removing a block
/// listener requires the identical block object, which Swift does not guarantee for a
/// stored closure, so block listeners registered from Swift can silently stay installed.
/// A function pointer plus a context pointer is removed reliably in `deinit`.
final class PropertyListener {
    private final class Context: Sendable {
        let handler: @MainActor @Sendable () -> Void
        let isActive = Atomic<Bool>(true)

        init(handler: @escaping @MainActor @Sendable () -> Void) {
            self.handler = handler
        }
    }

    private let objectID: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let context: Unmanaged<Context>

    /// Runs on a Core Audio notification thread; it only hops to the main actor.
    private static let proc: AudioObjectPropertyListenerProc = { _, _, _, clientData in
        guard let clientData else { return noErr }
        let context = Unmanaged<Context>.fromOpaque(clientData).takeUnretainedValue()
        guard context.isActive.load(ordering: .relaxed) else { return noErr }
        Task { @MainActor in
            if context.isActive.load(ordering: .relaxed) {
                context.handler()
            }
        }
        return noErr
    }

    init?(
        _ objectID: AudioObjectID,
        _ address: AudioObjectPropertyAddress,
        handler: @escaping @MainActor @Sendable () -> Void
    ) {
        self.objectID = objectID
        self.address = address
        self.context = Unmanaged.passRetained(Context(handler: handler))
        guard AudioObjectAddPropertyListener(objectID, &self.address, Self.proc, context.toOpaque()) == noErr else {
            context.release()
            return nil
        }
    }

    deinit {
        context.takeUnretainedValue().isActive.store(false, ordering: .relaxed)
        AudioObjectRemovePropertyListener(objectID, &address, Self.proc, context.toOpaque())
        // A notification may already be in flight on another thread, so the context
        // is released a little later instead of right away.
        let context = context
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
            context.release()
        }
    }
}
