import AVFoundation
import CMixerSupport

/// Whether an input captures system playback (loopback) or a hardware input (mic / line).
/// Raw values match the Windows preset schema (`Kind` field).
enum SourceKind: String {
    case loopback = "Loopback"
    case capture = "Capture"
}

/// A capture source that fills a `RingBuffer` with interleaved float frames.
protocol CaptureBackend: AnyObject {
    var ring: RingBuffer { get }
    @discardableResult func start() throws -> CaptureFormat
    func stop()
}

/// One mixer input: a capture backend + its ring, an `AVAudioSourceNode` that pulls from the
/// ring into the engine, and per-input volume / enable / peak state. Analogue of the Windows
/// `InputSource` (capture → ring → volume → meter chain).
///
/// Per-input gain and peak metering are applied inside the source node's real-time render
/// block (no allocation/locks): it reads interleaved frames from the C ring, applies the
/// effective gain, deinterleaves into the engine's buffers, and records the post-gain peak.
final class InputSource {
    let id: String
    let kind: SourceKind
    let deviceUID: String
    let deviceName: String
    let format: CaptureFormat
    let backend: CaptureBackend
    let sourceNode: AVAudioSourceNode
    /// 1-based hardware channels this input captures, or nil when it takes the device as-is.
    let channels: [Int]?

    private(set) var enabled = true
    private(set) var volume: Float = 1.0          // 0.0 ... 2.0 (1.0 = unity)
    private(set) var dead = false
    private(set) var deadReason = ""

    // Shared with the real-time render block via raw pointers (single writer = main thread).
    private let gainPtr: UnsafeMutablePointer<Float>     // effective gain: 0 when disabled
    private let peakPtr: UnsafeMutablePointer<Float>     // last post-gain peak (0...)
    private let scratch: UnsafeMutablePointer<Float>
    private let scratchCapacity: Int

    /// Most recent post-gain peak (linear 0...1+), for meters.
    var lastPeak: Float { peakPtr.pointee }

    init(id: String, kind: SourceKind, deviceUID: String, deviceName: String,
         backend: CaptureBackend, format: CaptureFormat, channels: [Int]? = nil) {
        self.id = id
        self.kind = kind
        self.deviceUID = deviceUID
        self.deviceName = deviceName
        self.backend = backend
        self.format = format
        self.channels = channels

        let channels = max(format.channels, 1)
        let maxFrames = 8192
        scratchCapacity = maxFrames * channels
        scratch = .allocate(capacity: scratchCapacity)
        gainPtr = .allocate(capacity: 1); gainPtr.pointee = 1.0
        peakPtr = .allocate(capacity: 1); peakPtr.pointee = 0

        // Capture only pointers / ints into the RT block — no ARC traffic.
        let ringPtr = backend.ring.raw
        let sPtr = scratch, sCap = scratchCapacity
        let gPtr = gainPtr, pPtr = peakPtr
        let ch = channels

        let nodeFormat = Self.makeFloatFormat(sampleRate: format.sampleRate, channels: channels)
        sourceNode = AVAudioSourceNode(format: nodeFormat) { _, _, frameCount, ablPtr in
            let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
            let frames = Int(frameCount)
            let want = min(frames * ch, sCap)
            let got = Int(vm_ring_read(ringPtr, sPtr, UInt32(want)))
            let gotFrames = got / ch
            let gain = gPtr.pointee
            var peak: Float = 0
            for c in 0..<ch {
                guard c < abl.count, let dst = abl[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                var f = 0
                while f < gotFrames {
                    let v = sPtr[f * ch + c] * gain
                    dst[f] = v
                    let a = v < 0 ? -v : v
                    if a > peak { peak = a }
                    f += 1
                }
                while f < frames { dst[f] = 0; f += 1 }   // zero-fill on underflow
            }
            pPtr.pointee = peak
            return noErr
        }
    }

    /// Render a channel selection compactly: `[1, 2]` → "1-2", `[1, 3, 4]` → "1,3-4".
    static func describeChannels(_ channels: [Int]) -> String {
        var parts: [String] = []
        var i = 0
        let sorted = channels.sorted()
        while i < sorted.count {
            var j = i
            while j + 1 < sorted.count, sorted[j + 1] == sorted[j] + 1 { j += 1 }
            parts.append(i == j ? "\(sorted[i])" : "\(sorted[i])-\(sorted[j])")
            i = j + 1
        }
        return parts.joined(separator: ",")
    }

    /// Build a non-interleaved float32 format for the engine. `AVAudioFormat(commonFormat:
    /// sampleRate:channels:interleaved:)` returns nil for channel counts with no standard
    /// layout (e.g. an interface / aggregate reporting >2 input channels), so fall back to a
    /// discrete channel layout for those — the mixer downmixes them into the stereo bus.
    static func makeFloatFormat(sampleRate: Double, channels: Int) -> AVAudioFormat {
        let rate = sampleRate > 0 ? sampleRate : 48000
        let count = max(channels, 1)
        if let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                 channels: AVAudioChannelCount(count), interleaved: false) {
            return f
        }
        let tag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(count)
        let layout = AVAudioChannelLayout(layoutTag: tag)
            ?? AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 2)!
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                             interleaved: false, channelLayout: layout)
    }

    func setVolume(_ v: Float) {
        volume = max(0, min(2, v))
        gainPtr.pointee = enabled ? volume : 0
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        gainPtr.pointee = on ? volume : 0
        if on { backend.ring.clear() }   // drop stale audio so re-enable doesn't replay it
    }

    func markDead(_ reason: String) {
        dead = true
        deadReason = reason
    }

    /// Stop the backend and free the RT buffers. Call after detaching the node from the engine.
    func teardown() {
        backend.stop()
        scratch.deallocate()
        gainPtr.deallocate()
        peakPtr.deallocate()
    }
}
