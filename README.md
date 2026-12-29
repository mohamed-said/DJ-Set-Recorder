# Set Recorder

A small macOS app for recording DJ sets straight from the mixer. Press Record (or ⌃⌥⌘R from any app) and the master mix is saved as a 24-bit WAV in `~/Music/DJ Sets`.

> **This project is completely vibe coded.** It was written with an AI coding assistant. Try it with a test recording before you rely on it for a set that matters.

## Supported hardware

- **Mixer:** Allen & Heath Xone:96 only
- **Computer:** macOS 14 or later only

More features and support for more mixers are planned.

## Features

- Records the master mix over USB (channels 11/12)
- Low, mid and high band history of the master, with the room left before the recording clips
- Peak and loudness (LUFS) for channels 1–4, each compared with the loudest, even with the fader down
- Light and dark modes
- Level meters, with warnings for clipping, silence, lost audio and low disk space
- If the mixer disconnects, recording resumes in a new file when it's back
- A recording stays playable even if the app is killed mid-set
- Menu bar controls and a global shortcut

## About the channel meters

The mixer sends channels 1–4 over USB straight from their input sockets, **before gain, EQ and fader**. They show how loud a track is at its source, not where your knobs are, so set the gain using the mixer's own lights. Sources played over USB from a computer, and channels A and B, don't appear.

A channel's maximums reset after 10 seconds of silence, or with its Reset button.

## Getting started

You need the Swift toolchain, which comes with Xcode or its Command Line Tools.

1. Run `./build.sh`, which creates `build/Set Recorder.app`.
2. Connect the Xone:96 by USB and set the USB 11/12 switch to **MST**.
3. Open the app and allow audio input when macOS asks. It may ask again after a rebuild.

## Development

`./test.sh` runs the tests without playing any sound. Tests that need BlackHole or the mixer are skipped if absent.

| Folder | Contents |
| --- | --- |
| `Sources/CRealtime` | Real-time audio capture |
| `Sources/RecorderCore` | Recording logic |
| `Sources/SetRecorder` | App interface |
| `Sources/coretests` | Tests |
