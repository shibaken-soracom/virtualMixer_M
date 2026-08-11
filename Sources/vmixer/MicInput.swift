import CoreAudio
import AudioToolbox
import CMixerSupport
import Foundation

/// Context handed (by raw pointer) to the AUHAL input render callback. Holds only value
/// types / pointers so the callback never touches the Swift runtime.
private struct MicContext {
    var unit: AudioUnit
    var ringPtr: OpaquePointer
    var scratch: UnsafeMutablePointer<Float>
    var channels: Int32
}

/// C input callback: pull the captured frames from the AUHAL unit into our scratch buffer,
/// then push them to the ring. Captures nothing (so it is @convention(c)-compatible).
private func micInputProc(_ refcon: UnsafeMutableRawPointer,
                          _ ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                          _ inTimeStamp: UnsafePointer<AudioTimeStamp>,
                          _ inBusNumber: UInt32,
                          _ inNumberFrames: UInt32,
                          _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    let ctx = refcon.assumingMemoryBound(to: MicContext.self)
    let channels = ctx.pointee.channels
    var abl = AudioBufferList()
    abl.mNumberBuffers = 1
    abl.mBuffers.mNumberChannels = UInt32(channels)
    abl.mBuffers.mDataByteSize = inNumberFrames * UInt32(channels) * 4
    abl.mBuffers.mData = UnsafeMutableRawPointer(ctx.pointee.scratch)
    let status = AudioUnitRender(ctx.pointee.unit, ioActionFlags, inTimeStamp,
                                 inBusNumber, inNumberFrames, &abl)
    if status == noErr {
        _ = vm_ring_write(ctx.pointee.ringPtr, ctx.pointee.scratch, inNumberFrames * UInt32(channels))
    }
    return status
}

/// Captures a single hardware input device (mic / line in) via an AUHAL input AudioUnit
/// bound to that device, delivering interleaved float frames into a `RingBuffer`.
final class MicInput: CaptureBackend {
    let ring: RingBuffer
    private(set) var format: CaptureFormat

    private let deviceID: AudioObjectID
    /// 1-based hardware input channels to capture, or nil for "every channel the device exposes".
    private let channelSelection: [Int]?
    private var unit: AudioUnit?
    private var context: UnsafeMutablePointer<MicContext>?
    private var scratch: UnsafeMutablePointer<Float>?
    private var started = false

    private static let maxFramesPerSlice: UInt32 = 4096
    private static let inputBus: AudioUnitElement = 1   // AUHAL input bus
    private static let outputBus: AudioUnitElement = 0

    /// `channels` are 1-based hardware input channel numbers (e.g. `[1, 2]`); nil captures all of
    /// them, which is only what you want on a plain 1–2 channel mic.
    init(deviceID: AudioObjectID, channels: [Int]? = nil) {
        self.deviceID = deviceID
        self.channelSelection = channels
        format = CaptureFormat(sampleRate: 48000, channels: 1)
        ring = RingBuffer(minFloats: 48000 * 2)
    }

    /// Default channel selection for a device with `inputChannels` hardware inputs.
    ///
    /// Multichannel interfaces expose far more than the mic you plugged in — ADAT, S/PDIF and, on
    /// units like the AudioFuse Studio, a hardware LOOPBACK pair carrying the computer's own
    /// playback. Capturing all of them folds system audio (and, when monitoring back to the same
    /// interface, a feedback loop) into the "mic" input, so default to the first pair and let the
    /// user pick explicitly with `add-input mic Cn <channels>`.
    static func defaultChannels(inputChannels: Int) -> [Int]? {
        inputChannels > 2 ? [1, 2] : nil
    }

    @discardableResult
    func start() throws -> CaptureFormat {
        precondition(!started, "MicInput already started")

        // 1. Instantiate an AUHAL output unit (used here in input mode).
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw CAError(status: -1, op: "AudioComponentFindNext(HALOutput)")
        }
        var u: AudioUnit?
        try checkCA(AudioComponentInstanceNew(comp, &u), "AudioComponentInstanceNew")
        let unit = u!
        self.unit = unit

        // 2. Enable input (bus 1), disable output (bus 0).
        var enable: UInt32 = 1
        try checkCA(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input,
                                         Self.inputBus, &enable, UInt32(MemoryLayout<UInt32>.size)),
                    "EnableIO(input)")
        var disable: UInt32 = 0
        try checkCA(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output,
                                         Self.outputBus, &disable, UInt32(MemoryLayout<UInt32>.size)),
                    "EnableIO(output)")

        // 3. Bind the unit to the chosen device.
        var dev = deviceID
        try checkCA(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                         0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size)),
                    "set CurrentDevice")

        // 4. Read the hardware input format (rate / channels) from the input scope of bus 1.
        var hw = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try checkCA(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                                         Self.inputBus, &hw, &size),
                    "get hardware StreamFormat")
        let hwChannels = max(Int(hw.mChannelsPerFrame), 1)
        let sampleRate = hw.mSampleRate > 0 ? hw.mSampleRate : 48000

        // 4b. Channel selection: a channel map on the *output* side of bus 1 has one entry per
        //     client channel holding the 0-based hardware input it is sourced from. Without it the
        //     client format takes every hardware channel and the mixer downmixes them all.
        if let selection = channelSelection {
            guard !selection.isEmpty else { throw SimpleError("no capture channels selected") }
            if let bad = selection.first(where: { $0 < 1 || $0 > hwChannels }) {
                throw SimpleError("channel \(bad) out of range (device has \(hwChannels) input channel(s))")
            }
            var map = selection.map { Int32($0 - 1) }
            try checkCA(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_ChannelMap,
                                             kAudioUnitScope_Output, Self.inputBus, &map,
                                             UInt32(MemoryLayout<Int32>.size * map.count)),
                        "set ChannelMap")
        }
        let channels = channelSelection?.count ?? hwChannels
        format = CaptureFormat(sampleRate: sampleRate, channels: channels)

        // 5. Ask the unit to hand us interleaved float32 at the same rate (output scope, bus 1).
        var client = AudioStreamBasicDescription()
        client.mSampleRate = sampleRate
        client.mFormatID = kAudioFormatLinearPCM
        client.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        client.mChannelsPerFrame = UInt32(channels)
        client.mBitsPerChannel = 32
        client.mFramesPerPacket = 1
        client.mBytesPerFrame = 4 * UInt32(channels)
        client.mBytesPerPacket = 4 * UInt32(channels)
        try checkCA(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output,
                                         Self.inputBus, &client, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                    "set client StreamFormat")

        // 6. Cap the slice size and preallocate the scratch buffer for AudioUnitRender.
        var maxFrames = Self.maxFramesPerSlice
        try checkCA(AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global,
                                         0, &maxFrames, UInt32(MemoryLayout<UInt32>.size)),
                    "set MaximumFramesPerSlice")
        let scratchFloats = Int(maxFrames) * channels
        let scratchPtr = UnsafeMutablePointer<Float>.allocate(capacity: scratchFloats)
        scratch = scratchPtr

        // 7. Build the callback context and install the input callback.
        let ctx = UnsafeMutablePointer<MicContext>.allocate(capacity: 1)
        ctx.initialize(to: MicContext(unit: unit, ringPtr: ring.raw,
                                      scratch: scratchPtr, channels: Int32(channels)))
        context = ctx
        var cb = AURenderCallbackStruct(inputProc: micInputProc, inputProcRefCon: UnsafeMutableRawPointer(ctx))
        try checkCA(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global,
                                         0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                    "set InputCallback")

        // 8. Initialize and start.
        try checkCA(AudioUnitInitialize(unit), "AudioUnitInitialize")
        try checkCA(AudioOutputUnitStart(unit), "AudioOutputUnitStart")
        started = true
        return format
    }

    func stop() {
        if let unit {
            if started { AudioOutputUnitStop(unit) }
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            self.unit = nil
        }
        if let context {
            context.deinitialize(count: 1)
            context.deallocate()
            self.context = nil
        }
        if let scratch {
            scratch.deallocate()
            self.scratch = nil
        }
        started = false
    }

    deinit { stop() }
}
