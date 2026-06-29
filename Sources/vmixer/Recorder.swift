import AudioToolbox
import CoreAudio
import Foundation

/// Writes interleaved float32 frames to a compressed AAC `.m4a` file via `ExtAudioFile`.
///
/// `ExtAudioFile` encodes float→AAC incrementally and correctly (unlike writing AAC directly
/// through `AVAudioFile`, which is known to corrupt output), so no temp-WAV/transcode step is
/// needed. `write` is called off the real-time thread (by the mixer's record-tap drain).
final class Recorder {
    private(set) var outputPath: String = ""
    private(set) var isRecording = false
    private(set) var framesWritten: Int = 0

    private var extFile: ExtAudioFileRef?
    private var channels = 2
    private let defaultBitRate: UInt32

    init(bitRate: UInt32 = 192_000) {
        self.defaultBitRate = bitRate
    }

    /// Open `path` for AAC writing at the given client PCM rate/channels.
    func start(path: String, sampleRate: Double, channels: Int, bitRate: UInt32? = nil) throws {
        precondition(!isRecording, "Recorder already recording")
        self.channels = channels

        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)

        // File (on-disk) format: AAC in an MPEG-4 (.m4a) container.
        var fileFormat = AudioStreamBasicDescription()
        fileFormat.mSampleRate = sampleRate
        fileFormat.mFormatID = kAudioFormatMPEG4AAC
        fileFormat.mChannelsPerFrame = UInt32(channels)
        fileFormat.mFramesPerPacket = 1024
        // Fill in the remaining (derived) fields so the encoder is fully specified.
        var infoSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        _ = AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &infoSize, &fileFormat)

        var ef: ExtAudioFileRef?
        try checkCA(ExtAudioFileCreateWithURL(url as CFURL, kAudioFileM4AType, &fileFormat, nil,
                                              AudioFileFlags.eraseFile.rawValue, &ef),
                    "ExtAudioFileCreateWithURL")
        extFile = ef

        // Client (in-memory) format we feed it: interleaved float32 PCM.
        var client = AudioStreamBasicDescription()
        client.mSampleRate = sampleRate
        client.mFormatID = kAudioFormatLinearPCM
        client.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        client.mChannelsPerFrame = UInt32(channels)
        client.mBitsPerChannel = 32
        client.mFramesPerPacket = 1
        client.mBytesPerFrame = 4 * UInt32(channels)
        client.mBytesPerPacket = 4 * UInt32(channels)
        try checkCA(ExtAudioFileSetProperty(ef!, kExtAudioFileProperty_ClientDataFormat,
                                            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client),
                    "set ClientDataFormat")

        // Best-effort encode bitrate (don't fail recording if the encoder rejects it).
        applyBitRate(bitRate ?? defaultBitRate)

        outputPath = url.path
        framesWritten = 0
        isRecording = true
    }

    private func applyBitRate(_ bitRate: UInt32) {
        guard let ef = extFile else { return }
        var converter: AudioConverterRef?
        var size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        guard ExtAudioFileGetProperty(ef, kExtAudioFileProperty_AudioConverter, &size, &converter) == noErr,
              let converter else { return }
        var br = bitRate
        if AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate,
                                     UInt32(MemoryLayout<UInt32>.size), &br) != noErr {
            FileHandle.standardError.write(Data("warn: encoder rejected bitrate \(bitRate)\n".utf8))
            return
        }
        // Re-apply the converter config (a NULL config) so ExtAudioFile picks up the bitrate.
        var config: CFArray? = nil
        withUnsafeMutablePointer(to: &config) { ptr in
            _ = ExtAudioFileSetProperty(ef, kExtAudioFileProperty_ConverterConfig,
                                        UInt32(MemoryLayout<CFArray?>.size), ptr)
        }
    }

    /// Write `frames` of interleaved float32 (called off the real-time thread).
    func write(_ src: UnsafePointer<Float>, frames: Int) throws {
        guard let ef = extFile, frames > 0 else { return }
        var abl = AudioBufferList()
        abl.mNumberBuffers = 1
        abl.mBuffers.mNumberChannels = UInt32(channels)
        abl.mBuffers.mDataByteSize = UInt32(frames * channels * MemoryLayout<Float>.size)
        abl.mBuffers.mData = UnsafeMutableRawPointer(mutating: src)
        try checkCA(ExtAudioFileWrite(ef, UInt32(frames), &abl), "ExtAudioFileWrite")
        framesWritten += frames
    }

    @discardableResult
    func stop() -> String {
        if let ef = extFile {
            ExtAudioFileDispose(ef)
            extFile = nil
        }
        isRecording = false
        return outputPath
    }

    deinit { _ = stop() }
}
