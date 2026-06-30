import Foundation
import CoreAudio
import CMixerSupport

// Spike CLI for milestones M1–M2. Final REPL arrives in M5.
//   vmixer rec <seconds> [out.m4a]      capture system (output) audio
//   vmixer recmic <seconds> [out.m4a]   capture the default input device (mic / line in)
//   vmixer selftest [out.m4a]           encode a 440 Hz sine (no permissions needed)

func die(_ message: String) -> Never {
    FileHandle.standardError.write(Data("vmixer: \(message)\n".utf8))
    exit(1)
}

func log(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func timestamp() -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyyMMdd_HHmmss"
    return f.string(from: Date())
}

/// Drain `ring` into a new AAC recording for `seconds`, then stop the producer and finalize.
/// Shared by every capture source (they all expose a `RingBuffer` + `CaptureFormat`).
func captureToFile(ring: RingBuffer, format: CaptureFormat, seconds: Double,
                   path: String, stopProducer: @escaping () -> Void) {
    let recorder = Recorder()
    do {
        try recorder.start(path: path, sampleRate: format.sampleRate, channels: format.channels)
    } catch {
        stopProducer()
        die("recorder start failed: \(error)")
    }
    log("recording for \(seconds)s → \(recorder.outputPath)")

    let channels = format.channels
    let blockFloats = 4096 * channels
    let buffer = UnsafeMutablePointer<Float>.allocate(capacity: blockFloats)
    defer { buffer.deallocate() }

    let ringPtr = ring.raw
    var maxAbs: Float = 0                 // written only by the consumer thread
    let done = DispatchSemaphore(value: 0)

    let consumer = Thread {
        while true {
            let got = Int(vm_ring_read(ringPtr, buffer, UInt32(blockFloats)))
            if got > 0 {
                var i = 0
                while i < got {
                    let v = abs(buffer[i]); if v > maxAbs { maxAbs = v }; i += 1
                }
                try? recorder.write(buffer, frames: got / channels)
            } else if Thread.current.isCancelled {
                break
            } else {
                usleep(3000)
            }
        }
        done.signal()
    }
    consumer.start()

    Thread.sleep(forTimeInterval: seconds)
    stopProducer()
    consumer.cancel()
    done.wait()
    let finalPath = recorder.stop()

    let peakDb = maxAbs > 0 ? 20 * log10(maxAbs) : -Float.infinity
    log(String(format: "wrote %.2fs (%d frames), peak %.1f dBFS → %@",
               Double(recorder.framesWritten) / format.sampleRate,
               recorder.framesWritten, peakDb, finalPath))
    if maxAbs < 1e-5 {
        log("""
        WARNING: captured only silence. If audio was present, grant your terminal the relevant \
        permission under System Settings ▸ Privacy & Security (Microphone for inputs; Screen & \
        System Audio Recording / Audio for system capture), then retry.
        """)
    }
    print(finalPath)
}

/// Minimal stdout sink for `TextOutputStream`-based printers. Uses the same stdio path as
/// `print` (not a direct fd write) so output never interleaves out of order.
struct StdoutStream: TextOutputStream {
    mutating func write(_ string: String) { Swift.print(string, terminator: "") }
}

// Line-buffer stdout so output ordering is correct even when piped (scripted automation),
// where stdio otherwise switches to full buffering.
setvbuf(stdout, nil, _IOLBF, 0)

// Core Audio process taps require macOS 14.4+. The deployment target already enforces this,
// but check at runtime for a friendly message rather than a dyld failure.
if !ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 14, minorVersion: 4, patchVersion: 0)) {
    die("requires macOS 14.4 or later (Core Audio process taps).")
}

let args = CommandLine.arguments
// A leading flag (currently only --no-restore) means "enter the REPL" rather than a subcommand.
let firstArg = args.count >= 2 ? args[1] : ""
let command = firstArg.hasPrefix("-") ? "" : firstArg

switch command {
case "", "repl":
    let repl = Repl()
    repl.run(restore: !args.contains("--no-restore"))

case "devices":
    var out = StdoutStream()
    DeviceCatalog().print(to: &out)

case "selftest":
    let path = args.count >= 3 ? args[2] : "recordings/selftest.m4a"
    let sr = 48000.0, ch = 2, frames = 96000
    let rec = Recorder()
    do { try rec.start(path: path, sampleRate: sr, channels: ch) }
    catch { die("selftest: recorder start failed: \(error)") }
    let buf = UnsafeMutablePointer<Float>.allocate(capacity: frames * ch)
    defer { buf.deallocate() }
    for f in 0..<frames {
        let s = Float(sin(2.0 * Double.pi * 440.0 * Double(f) / sr)) * 0.5
        buf[f * ch] = s; buf[f * ch + 1] = s
    }
    do { try rec.write(buf, frames: frames) } catch { die("selftest: write failed: \(error)") }
    log("selftest: wrote \(frames) frames of 440 Hz sine → \(rec.stop())")
    print(rec.outputPath)

case "rec":
    guard args.count >= 3, let seconds = Double(args[2]), seconds > 0 else {
        die("usage: vmixer rec <seconds> [out.m4a]")
    }
    let path = args.count >= 4 ? args[3] : "recordings/system_\(timestamp()).m4a"
    let tap = ProcessTap()
    let format: CaptureFormat
    do { format = try tap.start() } catch { die("failed to start system tap: \(error)") }
    log("system tap: \(Int(format.sampleRate)) Hz, \(format.channels) ch")
    captureToFile(ring: tap.ring, format: format, seconds: seconds, path: path) { tap.stop() }

case "recmic":
    guard args.count >= 3, let seconds = Double(args[2]), seconds > 0 else {
        die("usage: vmixer recmic <seconds> [out.m4a]")
    }
    let path = args.count >= 4 ? args[3] : "recordings/mic_\(timestamp()).m4a"
    let dev: AudioObjectID
    do { dev = try defaultInputDeviceID() } catch { die("no default input device: \(error)") }
    let mic = MicInput(deviceID: dev)
    let format: CaptureFormat
    do { format = try mic.start() } catch { die("failed to start mic input: \(error)") }
    log("mic input: \(Int(format.sampleRate)) Hz, \(format.channels) ch")
    captureToFile(ring: mic.ring, format: format, seconds: seconds, path: path) { mic.stop() }

case "mix":
    guard args.count >= 3, let seconds = Double(args[2]), seconds > 0 else {
        die("usage: vmixer mix <seconds> [out.m4a] [monitor]")
    }
    let path = args.count >= 4 ? args[3] : "recordings/mix_\(timestamp()).m4a"
    let wantMonitor = args.contains("monitor")
    let engine = MixerEngine()
    do {
        try engine.addInput(kind: .loopback, backend: ProcessTap(),
                            deviceUID: "system", deviceName: "System Audio")
        log("added system-audio input")
        if let dev = try? defaultInputDeviceID() {
            try engine.addInput(kind: .capture, backend: MicInput(deviceID: dev),
                                deviceUID: "default-input", deviceName: "Default Input")
            log("added default mic input")
        }
        if wantMonitor {
            try engine.setMonitor(deviceID: try defaultOutputDeviceID(),
                                  uid: "default-output", name: "Default Output")
            log("monitoring → default output (use headphones to avoid feedback)")
        } else {
            engine.monitorOff()
        }
        try engine.recStart(path: path)
        log("mixing system + mic for \(seconds)s → \(path)")
    } catch {
        engine.dispose()
        die("mix setup failed: \(error)")
    }
    Thread.sleep(forTimeInterval: seconds)
    let out = engine.recStop()
    log("recorded \(engine.recordedFrames) frames → \(out)")
    engine.dispose()
    print(out)

default:
    die("usage: vmixer <rec|recmic|mix> <seconds> [out.m4a] | selftest [out.m4a]")
}
