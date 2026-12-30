# Set Recorder: notes for coding agents

A macOS app (Swift Package, macOS 14+) that records DJ sets from a mixer over USB, meters the channels and reads track names from CDJs. `README.md` describes what it does for the user.

The quality bar: clean and safe, no bugs, no memory leaks, no security holes. A recording is someone's live set and can't be redone, so nothing may put it at risk.

## Commands

| Command | What it does |
| --- | --- |
| `./test.sh` | Builds and runs every test group. No sound is played. |
| `swift build -c release --product coretests && .build/release/coretests <group>` | One group |
| `./build.sh` | Builds and signs `build/Set Recorder.app` |
| `./install.sh --no-restart` | Builds and replaces the app in `/Applications`, unless it is open |
| `./install.sh` | The same, but restarts an open app. Does nothing while it is recording. |
| `swift icon/make-icon.swift [preview.png]` | Redraws the app icon |

There is no XCTest. Tests are functions in `Sources/coretests/main.swift`, registered in the `groups` dictionary. A new group also goes in the `groups` list in `test.sh`, or it never runs. A group is killed after 60 seconds.

Two entries are diagnostics for real hardware, not tests: `coretests devices` (what macOS sees of the mixer) and `coretests link` (what the players report). `link` can't get the network ports while the app is open.

## Layout

| Path | Contents |
| --- | --- |
| `Sources/CRealtime` | The audio callback and its lock-free buffer, in C |
| `Sources/RecorderCore` | All logic, with no UI |
| `Sources/SetRecorder` | SwiftUI app. `AppModel.swift` connects it to the logic. |
| `Sources/coretests` | Tests, with a fake mixer |

In `RecorderCore`:

- Recording: `Recorder` (what the Record button does, reconnecting, disk space), `CaptureSession` (drains the buffer to disk), `WAVWriter` (24-bit WAV, RF64 when large), `AudioDevice` (Core Audio, `LiveInput`), `Library` (file names)
- Metering: `MeterBank`, `Loudness` (BS.1770, frequency bands)
- Mixers: `MixerProfile` (USB layout and capabilities), `MixerMIDI`
- Tracks: `DJLink` (packet parsing), `DJLinkMonitor` (networking), `Tracklist`, `ClipLog`

## Rules

**Audio callback** (`rt_ioproc` in `CRealtime.c`): never lock, allocate, log or do I/O. One producer and one consumer per buffer.

**Recording comes first.** Meters have their own buffers and callbacks so they can't affect it, and recording works if they fail to start. Keep any new feature just as separate.

**Threads.** `AppModel` and `MeterModel` run on the main actor, and `Recorder` is used from one thread. Capture, metering and networking have their own threads and share state under an `NSLock`. A manual thread that creates Foundation objects needs an `autoreleasepool` in its loop (`DJLinkMonitor`'s has none, so keep autoreleased objects out of it or add one). `OBJC_DEBUG_MISSING_POOLS=YES` reports objects made without a pool. Stop the audio device before shutting down what it feeds.

**Never replace the installed app while it runs.** macOS then takes away its local network access: track lookups fail, and quitting takes minutes while macOS re-checks the microphone permission. `install.sh` takes care of this. While the app is open, compile with `swift build` rather than `build.sh`. The app stays in the menu bar when its window is closed, so check with `pgrep -x SetRecorder` that it has really quit.

**Network input is untrusted.** Check every length and offset from a player, keep the size limits and timeouts, and ignore senders outside the local network. The app reads from players and never sends playback commands.

**UI.** Full screen draws everything at its real size. Use `.type(_:)` for text, `.scaledButton()` for buttons and multiply sizes by `uiScale`. Never use `scaleEffect`: it makes text blurry. Values that change many times a second go in `MeterModel`, so the menu bar isn't redrawn with them.

**Full screen window.** SwiftUI keeps turning full screen off on the window, so `MainView` turns it back on. Don't remove that.

## Adding a mixer

Everything that differs between mixers is in `MixerProfile.swift`, plus the MIDI controller numbers in `MixerMIDI.swift`. Each is a `switch` without a `default`, so after adding a case to `MixerProfile.Model` the compiler lists every question to answer. Keep it that way: no `default`, and no `model == .xone96` anywhere else. Ask the profile instead.

1. Add the case and its USB layout, and answer what the compiler asks for.
2. Add its name to `matches(deviceName:)`, without catching a similar model.
3. Extend the `profiles` tests and the table in `README.md`. Some checks there already run for every mixer.

The app has exactly four channel meters. A mixer with fewer uses nil for the missing ones; more than four needs changes in `MeterBank` and the UI.

A mixer stays experimental until it has been tried on the real hardware.

## What has not been verified on hardware

- DJM-900 nexus: everything. It was built from the manual.
- How far into a track a clip happened: tested only against a simulated player.
- A full recorded set with its tracklist and clip files.

Reading title, artist, BPM and key was tried with XDJ-700s, and recording is for the Xone:96. Say what you couldn't test instead of assuming it works.

## Git

The repository uses SHA-256 object names. One commit per feature: a short subject, then `-` bullets saying what changed and why. Commit and push only when asked.
