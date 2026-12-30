# Set Recorder

A small macOS app for recording DJ sets straight from the mixer. Press Record (or ⌃⌥⌘R from any app) and the master mix is saved as a 24-bit WAV in `~/Music/DJ Sets`.

> **This project is completely vibe coded.** It was written with an AI coding assistant. Try it with a test recording before you rely on it for a set that matters.

## Supported hardware

| Mixer | Status |
| --- | --- |
| Allen & Heath Xone:96 | Supported |
| Pioneer DJ DJM-900 nexus (not nexus 2) | **Experimental:** built from the manual, never tried on the mixer |

Choose your mixer from the menu at the top left. Needs macOS 14 or later.

### DJM-900 nexus setup

1. Install Pioneer DJ's driver. Pioneer doesn't list this mixer for macOS 26.
2. In Pioneer's settings utility, under Mixer Output, set three channels to their Timecode input (CD/LINE or DIGITAL) and the fourth to REC OUT. Pick the same fourth channel in the app. That channel has no meter.
3. For trim, EQ and fader positions, turn on MIDI on the mixer and hold START/STOP for a second.

When trying it for the first time, run `swift build -c release --product coretests && .build/release/coretests devices` to see what macOS receives.

## Features

- Records the master mix over USB
- Low, mid and high band history of the master, with the room left before the recording clips
- Peak and loudness (LUFS) for channels 1–4, each compared with the loudest, even with the fader down
- Light and dark modes
- Full screen mode for the booth (⌃⌘F, Esc to leave)
- Loudest point of the whole mix (LUFS, when it happened, highest peak), also noted in the tracklist, and the loudest since the app opened
- A log of every time the master clipped: when, how long, which band, what was playing and how far into each track
- Automatic tracklist from CDJs/XDJs on the network, kept whenever the app is open
- Level meters, with warnings for clipping, silence, lost audio and low disk space
- If the mixer disconnects, recording resumes in a new file when it's back
- A recording stays playable even if the app is killed mid-set
- Menu bar controls and a global shortcut

## About the channel meters

The Xone:96 sends channels 1–4 over USB straight from their input sockets, **before gain, EQ and fader**. They show how loud a track is at its source, not where your knobs are, so set the gain using the mixer's own lights. Sources played over USB from a computer, and channels A and B, don't appear.

An estimate (≈) appears after one second of sound and becomes exact after three. "Now" is the last three seconds; the maximum is the loudest three seconds since the channel started playing. When a channel plays again after two seconds or more of silence, it is measured afresh, so a new track never keeps the old one's figure. This works from the sound alone, without a network connection to the players. Ten seconds of silence, or the Reset button, clears the channel.

## Automatic tracklist

Connect the players' LINK network to your Mac with a cable. While it is open, the app joins as a free player number (it needs one of the four) and reads what is loaded. It keeps a `<date> Session tracklist.txt` with times of day, and while you record also `<recording> tracklist.txt` with positions in the audio. A track is listed once it has played for 60 seconds without stopping, because the players can't tell whether it's in the mix. It uses Pioneer's undocumented PRO DJ LINK protocol, so a firmware update could break it. Tried with XDJ-700s.

## Getting started

You need the Swift toolchain, which comes with Xcode or its Command Line Tools.

1. Run `./build.sh`, which creates `build/Set Recorder.app`.
2. Connect your mixer by USB. On a Xone:96, set the USB 11/12 switch to **MST**.
3. Open the app and allow audio input when macOS asks. It may ask again after a rebuild.

To build and install into Applications in one step, run `./install.sh`. With `--watch` it does so after every change. It never restarts the app while it is recording.

## Development

`./test.sh` runs the tests without playing any sound. Tests that need BlackHole or the mixer are skipped if absent.

| Folder | Contents |
| --- | --- |
| `Sources/CRealtime` | Real-time audio capture |
| `Sources/RecorderCore` | Recording logic |
| `Sources/SetRecorder` | App interface |
| `Sources/coretests` | Tests |
