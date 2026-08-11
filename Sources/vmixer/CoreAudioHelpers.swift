import CoreAudio
import AudioToolbox
import Foundation

/// Sample rate + channel count a capture source delivers (interleaved float frames).
struct CaptureFormat {
    let sampleRate: Double
    let channels: Int
}

/// The system's current default input device, or throws if unavailable.
func defaultInputDeviceID() throws -> AudioObjectID {
    var dev = AudioObjectID(kAudioObjectUnknown)
    try caGet(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, into: &dev)
    return dev
}

/// The system's current default output device, or throws if unavailable.
func defaultOutputDeviceID() throws -> AudioObjectID {
    var dev = AudioObjectID(kAudioObjectUnknown)
    try caGet(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, into: &dev)
    return dev
}

/// The Core Audio process-object for a given PID (used to exclude a process from a global tap).
func processObject(for pid: pid_t) throws -> AudioObjectID {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    var pidValue = pid
    var object = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                            UInt32(MemoryLayout<pid_t>.size), &pidValue, &size, &object)
    try checkCA(status, "TranslatePIDToProcessObject")
    return object
}

/// Read a CFString-valued Core Audio property, or nil when the object doesn't publish one.
func caGetString(_ object: AudioObjectID,
                 _ selector: AudioObjectPropertySelector,
                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                 element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> String? {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    // The property follows the CF Create rule (returns +1); takeRetainedValue balances it.
    var result: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = withUnsafeMutablePointer(to: &result) {
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
    }
    guard status == noErr, let cf = result else { return nil }
    let string = cf.takeRetainedValue() as String
    return string.isEmpty ? nil : string
}

/// Per-channel names of a device's input scope, e.g. "MIC/LINE/INST 1" … "LOOPBACK Right".
/// Channels the driver leaves unnamed come back as "channel N".
func inputChannelNames(_ device: AudioObjectID, count: Int) -> [String] {
    guard count > 0 else { return [] }
    return (1...count).map { channel in
        caGetString(device, kAudioObjectPropertyElementName,
                    scope: kAudioObjectPropertyScopeInput,
                    element: AudioObjectPropertyElement(channel)) ?? "channel \(channel)"
    }
}

/// An error carrying a Core Audio `OSStatus` and the operation that produced it.
struct CAError: Error, CustomStringConvertible {
    let status: OSStatus
    let op: String
    var description: String { "\(op) failed: OSStatus \(status) (\(fourCCString(status)))" }
}

@inline(__always)
func checkCA(_ status: OSStatus, _ op: @autoclosure () -> String) throws {
    if status != noErr { throw CAError(status: status, op: op()) }
}

/// Render a four-char-code (or numeric OSStatus) as a readable string, e.g. 'who?' / '1852797029'.
func fourCCString(_ value: OSStatus) -> String {
    let n = UInt32(bitPattern: value)
    let bytes = [UInt8(n >> 24 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)]
    if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) {
        return "'" + String(bytes: bytes, encoding: .ascii)! + "'"
    }
    return String(value)
}

func fourCCString(_ selector: AudioObjectPropertySelector) -> String {
    fourCCString(OSStatus(bitPattern: selector))
}

/// Read a fixed-layout Core Audio property into `value`.
func caGet<T>(_ object: AudioObjectID,
              _ selector: AudioObjectPropertySelector,
              scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
              element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
              into value: inout T) throws {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    var size = UInt32(MemoryLayout<T>.stride)
    let status = withUnsafeMutablePointer(to: &value) { ptr in
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, ptr)
    }
    try checkCA(status, "AudioObjectGetPropertyData(\(fourCCString(selector)))")
}

/// Read a variable-length Core Audio property as raw bytes.
func caGetData(_ object: AudioObjectID,
               _ selector: AudioObjectPropertySelector,
               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
               element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) throws -> Data {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    var size: UInt32 = 0
    try checkCA(AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size),
                "AudioObjectGetPropertyDataSize(\(fourCCString(selector)))")
    var data = Data(count: Int(size))
    try data.withUnsafeMutableBytes { raw in
        try checkCA(AudioObjectGetPropertyData(object, &address, 0, nil, &size, raw.baseAddress!),
                    "AudioObjectGetPropertyData(\(fourCCString(selector)))")
    }
    return data
}
