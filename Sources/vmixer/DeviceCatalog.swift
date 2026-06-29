import CoreAudio
import Foundation

/// A Core Audio device, the macOS analogue of the Windows tool's `MMDevice`.
/// Identity is the stable device **UID** (used in presets and the feedback guard).
struct AudioDevice {
    let id: AudioObjectID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int
    let sampleRate: Double
}

/// Enumerates Core Audio devices and assigns stable per-session indices: render
/// (output-capable) devices are `R0, R1, …` and capture (input-capable) devices `C0, C1, …`.
/// A combo device with both input and output streams appears in both lists. Mirrors the
/// Windows `DeviceCatalog` (R/C indexing, default markers, find-by-UID-then-name).
final class DeviceCatalog {
    private(set) var renderDevices: [AudioDevice] = []
    private(set) var captureDevices: [AudioDevice] = []
    private(set) var defaultRenderUID: String?
    private(set) var defaultCaptureUID: String?

    init() { refresh() }

    func refresh() {
        renderDevices.removeAll()
        captureDevices.removeAll()

        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let data = try? caGetData(system, kAudioHardwarePropertyDevices) else { return }
        let ids = data.withUnsafeBytes { Array($0.bindMemory(to: AudioObjectID.self)) }

        for id in ids where id != kAudioObjectUnknown {
            let device = readDevice(id)
            if device.outputChannels > 0 { renderDevices.append(device) }
            if device.inputChannels > 0 { captureDevices.append(device) }
        }
        defaultRenderUID = (try? defaultOutputDeviceID()).map(uid(for:)) ?? nil
        defaultCaptureUID = (try? defaultInputDeviceID()).map(uid(for:)) ?? nil
    }

    // MARK: - Lookup

    func render(_ index: Int) -> AudioDevice? {
        renderDevices.indices.contains(index) ? renderDevices[index] : nil
    }
    func capture(_ index: Int) -> AudioDevice? {
        captureDevices.indices.contains(index) ? captureDevices[index] : nil
    }

    /// Match by UID first, then by friendly name — used to restore presets across re-enumeration.
    func findRender(uid: String, name: String) -> AudioDevice? { find(in: renderDevices, uid: uid, name: name) }
    func findCapture(uid: String, name: String) -> AudioDevice? { find(in: captureDevices, uid: uid, name: name) }

    private func find(in list: [AudioDevice], uid: String, name: String) -> AudioDevice? {
        list.first { $0.uid == uid } ?? list.first { $0.name == name }
    }

    // MARK: - Printing

    func print(to out: inout some TextOutputStream) {
        Swift.print("Render devices (output — loopback source / monitor):", to: &out)
        if renderDevices.isEmpty { Swift.print("  (none)", to: &out) }
        for (i, d) in renderDevices.enumerated() {
            let star = d.uid == defaultRenderUID ? "*" : " "
            Swift.print("  R\(i) \(star) \(d.name)  [\(d.outputChannels)ch \(Int(d.sampleRate))Hz]", to: &out)
        }
        Swift.print("Capture devices (input — mic / line):", to: &out)
        if captureDevices.isEmpty { Swift.print("  (none)", to: &out) }
        for (i, d) in captureDevices.enumerated() {
            let star = d.uid == defaultCaptureUID ? "*" : " "
            Swift.print("  C\(i) \(star) \(d.name)  [\(d.inputChannels)ch \(Int(d.sampleRate))Hz]", to: &out)
        }
    }

    // MARK: - Reading a device

    private func readDevice(_ id: AudioObjectID) -> AudioDevice {
        AudioDevice(id: id,
                    uid: stringProperty(id, kAudioDevicePropertyDeviceUID),
                    name: stringProperty(id, kAudioObjectPropertyName),
                    inputChannels: channelCount(id, scope: kAudioObjectPropertyScopeInput),
                    outputChannels: channelCount(id, scope: kAudioObjectPropertyScopeOutput),
                    sampleRate: sampleRate(id))
    }

    private func uid(for id: AudioObjectID) -> String { stringProperty(id, kAudioDevicePropertyDeviceUID) }

    private func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        var address = AudioObjectPropertyAddress(mSelector: selector,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        // The property follows the CF Create rule (returns +1); takeRetainedValue balances it.
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &result) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let cf = result else { return "" }
        return cf.takeRetainedValue() as String
    }

    private func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        guard let data = try? caGetData(id, kAudioDevicePropertyStreamConfiguration, scope: scope) else { return 0 }
        return data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            let listPtr = UnsafeMutableAudioBufferListPointer(
                UnsafeMutablePointer(mutating: base.assumingMemoryBound(to: AudioBufferList.self)))
            return listPtr.reduce(0) { $0 + Int($1.mNumberChannels) }
        }
    }

    private func sampleRate(_ id: AudioObjectID) -> Double {
        var rate: Float64 = 0
        try? caGet(id, kAudioDevicePropertyNominalSampleRate, into: &rate)
        return rate
    }
}
