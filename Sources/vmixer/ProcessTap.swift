import CoreAudio
import AudioToolbox
import CMixerSupport
import Foundation

/// Captures system (output) audio via a Core Audio process tap fed into a private aggregate
/// device, delivering interleaved float frames into a `RingBuffer`. macOS 14.4+.
///
/// Lifecycle: `CATapDescription` → `AudioHardwareCreateProcessTap` → private aggregate device
/// (with the tap in its tap-list) → `AudioDeviceCreateIOProcIDWithBlock` → `AudioDeviceStart`.
/// Teardown runs in reverse. The IOProc block is hard-real-time: it only interleaves (if
/// needed) into a preallocated scratch buffer and writes to the ring via the C API.
final class ProcessTap: CaptureBackend {
    let ring: RingBuffer
    private(set) var format: CaptureFormat

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var ioBlock: AudioDeviceIOBlock?
    private var scratch: UnsafeMutablePointer<Float>?
    private var scratchCapacityFloats = 0
    private var started = false

    /// Max frames we expect per IOProc call; scratch is sized to this × channels.
    private static let maxFramesPerCall = 16384

    init() {
        // Placeholder format until start() reads the real one; ring sized generously (~1s stereo).
        format = CaptureFormat(sampleRate: 48000, channels: 2)
        ring = RingBuffer(minFloats: 48000 * 2)
    }

    /// Create the tap + aggregate, install the IOProc, and start capture.
    /// Returns the negotiated capture format.
    @discardableResult
    func start() throws -> CaptureFormat {
        precondition(!started, "ProcessTap already started")

        // 1. Global tap of all processes' output, EXCLUDING ourselves so our own monitor
        //    output isn't recaptured (which would feed back). Stereo. The default mute
        //    behaviour leaves the tapped audio audible on its normal output.
        var excluded: [AudioObjectID] = []
        if let selfObject = try? processObject(for: getpid()), selfObject != kAudioObjectUnknown {
            excluded = [selfObject]
        }
        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        tapDescription.uuid = UUID()
        tapDescription.name = "vmixer-system-tap"

        try checkCA(AudioHardwareCreateProcessTap(tapDescription, &tapID),
                    "AudioHardwareCreateProcessTap")

        // 2. Read the tap's stream format (rate / channels / interleaving).
        var asbd = AudioStreamBasicDescription()
        try caGet(tapID, kAudioTapPropertyFormat, into: &asbd)
        let channels = Int(asbd.mChannelsPerFrame)
        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48000
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        format = CaptureFormat(sampleRate: sampleRate, channels: channels)

        // 3. Private aggregate device that contains the tap.
        let aggUID = "vmixer-tap-\(UUID().uuidString)"
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "vmixer-tap",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [
                [
                    kAudioSubTapUIDKey as String: tapDescription.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey as String: true,
                ]
            ],
        ]
        try checkCA(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID),
                    "AudioHardwareCreateAggregateDevice")

        // 4. Preallocate scratch for interleaving (real-time path must not allocate).
        scratchCapacityFloats = Self.maxFramesPerCall * max(channels, 1)
        scratch = UnsafeMutablePointer<Float>.allocate(capacity: scratchCapacityFloats)

        // Locals captured by value into the RT block (pointers + ints — no ARC traffic).
        let ringPtr = ring.raw
        let scratchPtr = scratch!
        let scratchCap = scratchCapacityFloats
        let chCount = channels

        let block: AudioDeviceIOBlock = { _, inInputData, _, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let bufferCount = abl.count
            if bufferCount == 0 { return }

            if !isNonInterleaved || bufferCount == 1 {
                // Interleaved (or single buffer): write straight from the device buffer.
                let buf = abl[0]
                guard let data = buf.mData else { return }
                var floats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
                if floats > scratchCap { floats = scratchCap }
                _ = vm_ring_write(ringPtr, data.assumingMemoryBound(to: Float.self), UInt32(floats))
                return
            }

            // Non-interleaved: one buffer per channel — interleave into scratch.
            let usableChannels = min(bufferCount, chCount)
            var frames = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.size
            let maxFrames = scratchCap / chCount
            if frames > maxFrames { frames = maxFrames }
            for c in 0..<chCount {
                if c < usableChannels, let src = abl[c].mData?.assumingMemoryBound(to: Float.self) {
                    var f = 0
                    while f < frames { scratchPtr[f * chCount + c] = src[f]; f += 1 }
                } else {
                    var f = 0
                    while f < frames { scratchPtr[f * chCount + c] = 0; f += 1 }
                }
            }
            _ = vm_ring_write(ringPtr, scratchPtr, UInt32(frames * chCount))
        }
        ioBlock = block

        try checkCA(AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil, block),
                    "AudioDeviceCreateIOProcIDWithBlock")
        try checkCA(AudioDeviceStart(aggregateID, ioProcID), "AudioDeviceStart")
        started = true
        return format
    }

    func stop() {
        if started, ioProcID != nil {
            AudioDeviceStop(aggregateID, ioProcID)
        }
        if let ioProcID {
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            self.ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        if let scratch {
            scratch.deallocate()
            self.scratch = nil
        }
        ioBlock = nil
        started = false
    }

    deinit { stop() }
}
