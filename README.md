# audio_monitor

A lightweight audio meter bar for macOS that stays on top of your DAW. It docks as a thin horizontal or vertical strip at a screen edge, or runs as a dashboard window or full screen (e.g. on a second monitor), and shows levels, loudness, spectrum and stereo image of what Ableton Live is playing.

![audio_monitor in window mode with the dashboard layout](docs/dashboard.png)

*Window / full-screen dashboard, e.g. on a second monitor. Below: the same views as a bar docked at a screen edge.*

![audio_monitor as a docked bar](docs/bar.png)

It was built as a personal alternative to [MiniMeters](https://minimeters.app/), whose *Default Output Capture* is unreliable on macOS Tahoe. Instead of capturing the output device, audio_monitor taps the Ableton Live process directly with a Core Audio process tap. The focus is on low CPU use and low latency.

## Features

- **Level meters**: sample peak, 300 ms RMS, peak hold and clip indicator, with a dB scale
- **Loudness** (EBU R128 / ITU-R BS.1770-4): momentary, short-term and integrated LUFS, a loudness bar and a target (−14, −16, −23 LUFS…) that colors the readouts
- **Spectrum**: 4096-point FFT, log frequency axis, 4.5 dB/oct tilt
- **Spectrogram**: scrolling history (5–30 s)
- **Waveform history**: scrolling peak/RMS envelope, optionally colored by its low/mid/high energy
- **Oscilloscope**: 5–100 ms window, mid or L/R overlay, optional zero-crossing trigger
- **Goniometer** (vectorscope) and **stereo correlation** meter, with auto gain
- **CPU readout** of the app itself
- Docking to any screen edge, five thickness steps (48–200 pt), free floating, click-through
- **Window** and **Full Screen** display modes with a dashboard layout, e.g. for a second monitor (Display menu, with a screen picker; Esc leaves full screen)
- Rendering pauses completely when the audio is silent or the bar is hidden

Everything is configured from the right-click menu on the bar or from the menu bar icon. Double-click the bar to reset the integrated loudness.

## Requirements

- macOS 26 (Tahoe) or later, Apple silicon
- Swift 6.2 toolchain (Xcode or the Command Line Tools; Xcode itself is not required)
- Ableton Live, or use the **All System Audio** source for any other app

## Build and run

```bash
./build.sh
```

```bash
open build/audio_monitor.app
```

On first launch macOS asks for permission to capture audio (*System Settings → Privacy & Security → Screen & System Audio Recording*). The bar shows *Waiting for Ableton Live…* until Live is running.

The build is ad-hoc signed by default, which makes macOS ask for the capture permission again after every rebuild. To avoid that, sign with a certificate from your keychain:

```bash
SIGN_ID="Apple Development: Your Name (TEAMID)" ./build.sh
```

## How it works

| Stage | Thread | What happens |
|---|---|---|
| Capture | Core Audio IO thread | A process tap on Live (by bundle ID) feeds a private aggregate device with a 256-frame buffer. The IO proc copies the stereo frames into a lock-free ring buffer and runs the loudness meter. Nothing allocates or locks. |
| Analysis | Main thread, once per frame | Peak, RMS, correlation and one FFT shared by spectrum and spectrogram (Accelerate/vDSP). Only the samples that arrived since the previous frame are processed. |
| Rendering | Main thread | Metal. Every bar, line, dot and glyph is an instanced quad, drawn in one draw call per frame. Text comes from a glyph atlas. The spectrogram is a ring texture that receives one column at a time. |

The tap is rebuilt automatically when Live starts or quits, or when the default output device changes.

**CPU use.** Most of the cost is macOS presenting frames, not the analysis. With every view on and the bar at full screen width on an M-series Mac, the app uses roughly 5 % of one core at 30 fps (the default) and roughly 8 % at 60 fps. It uses under 0.5 % while paused on silence.

### Source layout

| File | Purpose |
|---|---|
| `AudioCapture.swift` | Process tap, aggregate device, IO proc, device and process listeners |
| `RingBuffer.swift` | Lock-free single-producer stereo ring buffer |
| `LoudnessMeter.swift` | BS.1770-4 K-weighting, momentary / short-term / gated integrated loudness |
| `Analyzer.swift` | Meters, correlation, FFT bands, spectrogram column, oscilloscope trigger |
| `WaveformHistory.swift` | Scrolling peak/RMS columns with band coloring |
| `Renderer.swift` | Layout and Metal rendering of all views |
| `GlyphAtlas.swift` | Bitmap font texture for labels and readouts |
| `MeterPanel.swift` | Always-on-top, non-activating panel |
| `AppDelegate.swift` | Settings, menus, docking, idle handling, debug tools |
| `SelfTest.swift` | Loudness and correlation self-tests |

## Development

These switches help when working on the app:

| Command | Effect |
|---|---|
| `build/audio_monitor.app/Contents/MacOS/audio_monitor --selftest` | Runs the EBU Tech 3341 loudness cases and correlation tests, then exits |
| `AM_TESTSIGNAL=1 build/audio_monitor.app/Contents/MacOS/audio_monitor` | Feeds a synthetic sweep plus bass tone instead of capturing audio |
| `AM_DEBUG=/tmp/am.log …` | Writes one status line per second (capture state, levels, loudness) |
| `AM_SNAPSHOT=/tmp/shots …` | Renders several layouts offscreen to PNG files after 4 s |

Settings are stored in the `local.audiomonitor` defaults domain. `defaults delete local.audiomonitor` resets them.

## License

[MIT](LICENSE)
