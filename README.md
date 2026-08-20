# vmixer (macOS)

A CLI virtual audio mixer for macOS — the native counterpart of the Windows tool
[shibaken-soracom/virtualMixer](https://github.com/shibaken-soracom/virtualMixer).
It captures **system (output) audio** via Core Audio process
taps plus one or more **microphone / line inputs**, mixes them with per-input volume, and
lets you **record the mix to M4A (AAC)** and/or **monitor** it live through another output
device.

Uses only Apple frameworks (Core Audio + AVFoundation) — **no virtual audio driver required**
(no BlackHole/Soundflower install).

> **Scope:** like the Windows tool, the mix goes to a **recording** and/or **live monitor**
> only — it is not exposed as a virtual microphone other apps can select.

> **Sibling project:** a Windows version lives at
> [shibaken-soracom/virtualMixer](https://github.com/shibaken-soracom/virtualMixer).
> Both provide essentially the same features and commands, but the implementations are
> entirely separate — each is built on its OS-native audio stack (Core Audio /
> AVFoundation here vs. WASAPI / Media Foundation on Windows) and shares no code.

## Requirements

- **macOS 14.4 or later** — Core Audio process taps and their audio-capture permission
  landed in 14.4.
- Swift toolchain (Xcode or Command Line Tools) to build.

## Build & run

```bash
swift build -c release
.build/release/vmixer            # interactive REPL

# or, with a stable code signature (recommended — see "Permissions" below):
Scripts/build-and-sign.sh release
```

On launch it prints the device list and a `>` prompt. Type `help` for commands. `<Tab>`
auto-completes commands, sub-commands, device ids (`R0`/`C0`…) and input ids (`i0`…).

## Permissions (important)

macOS gates audio capture behind TCC privacy permissions, and a command-line tool's
permission is attributed to the **terminal it runs in** (Terminal.app, iTerm, VS Code…),
not to `vmixer` itself. On first capture you should see a system prompt; if it doesn't
appear, grant your terminal access manually:

- **System Settings ▸ Privacy & Security ▸ Microphone** — for mic / line inputs.
- **System Settings ▸ Privacy & Security ▸ Screen & System Audio Recording** (Audio) — for
  system-audio capture.

`vmixer` prints a clear warning if it captures only silence (the usual sign of a missing
grant). TCC ties grants to the binary's code signature, so build with a **stable identity**
(`Scripts/build-and-sign.sh`) rather than re-signing ad-hoc each build, to avoid re-prompts.

## Quick start

```text
add-input loopback        # capture system audio (all output)
add-input mic C0          # add a microphone (see 'devices' for the C-index)
vol i0 80                 # system audio down to 80%
vol i1 120                # mic boosted to 120%
levels                    # watch live meters (Esc/Enter/q to return)
monitor R1                # hear the mix on a DIFFERENT device than you capture
rec start podcast         # record → recordings/podcast.m4a
rec stop
open                      # reveal the recordings/ folder in Finder
save podcast              # remember this setup as a preset
quit
```

## Commands

| Command | Description |
|---|---|
| `devices` | list render (`R0..`) and capture (`C0..`) devices; `*` = added as input |
| `refresh` | re-enumerate devices |
| `channels Cn` | list a capture device's input channel names (`MIC/LINE/INST 1`, `LOOPBACK Left`, …) |
| `add-input loopback [Rn]` | add a system-audio (loopback) input |
| `add-input mic Cn [channels]` | add a microphone / line capture input, optionally picking channels (`1-2`, `3`, `1,3-4`, `all`) |
| `inputs` | list current mixer inputs (id / state / volume / device) |
| `mute <id>` | drop an input out of the mix without removing it (un-mute is instant; volume/id kept) |
| `unmute <id>` | route a muted input back into the mix |
| `remove-input <id>` | remove an input entirely and close its capture device |
| `vol <id> <0-200>` | set input volume (`100` = unity, up to `200` = +6 dB) |
| `monitor Rn` / `monitor off` | play the mix out to render device `Rn`, or stop |
| `rec start [name]` / `rec stop` | record into `recordings/` (default `mix_<timestamp>.m4a`); `.m4a` is appended if missing, and any path components in `name` are stripped |
| `open` | open the `recordings/` folder in Finder |
| `status` | show engine status (format, monitor, recording time, per-input list) |
| `levels` | live per-input dBFS meters (Esc/Enter/q to return) |
| `complete <text>` | show Tab-completion candidates for a partial command |
| `save <name>` / `load <name>` / `presets` | manage presets (`presets/<name>.json`) |
| `forget` | clear the auto-saved session (next launch starts empty) |
| `help` | in-app help |
| `quit` / `exit` | shut down cleanly |

`add-input loopback [Rn]` captures **all** system output (Core Audio taps are global, not
per-device); the optional `Rn` is recorded for display only.

### Mic channels on multichannel interfaces

An audio interface publishes every input it has as one device — an AudioFuse Studio is a single
20-channel capture device covering mic/line 1-4, phono, Bluetooth, S/PDIF, ADAT **and a hardware
`LOOPBACK` pair that carries the computer's own playback**. Taking the device as-is would sum all
of them into the mix, so the system audio you added as a loopback input would come back a second
time through the "mic" (and, if you also `monitor` to that interface, loop back on itself).

`add-input mic Cn` therefore captures only the **first two channels** of a device with more than
two inputs, and mic inputs remember their selection in presets and the auto-saved session. Run
`channels Cn` to see what each channel is, then pick explicitly:

```text
channels C1                 # 1 MIC/LINE/INST 1 … 19 LOOPBACK Left, 20 LOOPBACK Right
add-input mic C1 3-4        # capture the mic plugged into inputs 3/4
add-input mic C1 all        # old behaviour: every channel, downmixed
```

## Session

The mixer auto-saves your inputs + monitor on every change and restores them on the next
launch. Use `forget` to clear the saved session (next launch starts empty), or launch with
`--no-restore` to skip restoring once.

## How it works

```text
ProcessTap (system audio) ─IOProc▶ ring ─▶ AVAudioSourceNode ┐
AUHAL input (mic)         ─cb────▶ ring ─▶ AVAudioSourceNode ─┤
                                                              ▼
                                          mixNode ──(record tap → AAC/.m4a)
                                             │
                                       mainMixerNode (monitor volume) ─▶ output device
```

- Mix bus is **48 kHz / stereo / float32**; recordings are AAC `.m4a` (192 kbps) via
  `ExtAudioFile`.
- Each capture source runs on its own real-time callback into a lock-free C ring buffer;
  per-input source nodes pull from those rings on the engine's clock — so the engine's own
  render thread drives mixing, monitoring, recording, and meters (no separate pump).
- The system tap excludes `vmixer`'s own process, so monitoring the mix does not feed back
  into the capture.

## Presets

`save`/`load` use `presets/<name>.json`, schema-compatible with the Windows tool. Devices
are matched by stable **UID** then name; inputs whose device is missing are skipped with a
notice.

## Scripting

When stdin is not a TTY the line editor falls back to plain reads and `levels` prints a
single snapshot, so you can drive `vmixer` from a pipe:

```bash
printf 'add-input loopback\nrec start out.m4a\n' | vmixer
```

## Distribution (signed / notarized)

For sharing a binary, sign with a **Developer ID Application** identity + hardened runtime
(the embedded `Info.plist` and `vmixer.entitlements` are already wired into the build), then
notarize:

```bash
VMIXER_SIGN_IDENTITY="Developer ID Application: …" Scripts/build-and-sign.sh release
xcrun notarytool submit <zip-of-binary> --keychain-profile <profile> --wait
```

A bare CLI binary can't be stapled directly; distribute it inside a `.zip`/`.pkg`, or via a
Homebrew tap (build-from-source formula in `HomebrewFormula/vmixer.rb`).

## License

MIT (matches the Windows tool).
