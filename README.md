# Set Recorder

Records the master mix of an Allen & Heath Xone:96 (USB 11/12) to 24-bit WAV in `~/Music/DJ Sets`.
On the mixer, set the USB 11/12 switch to MST.

- `./build.sh` builds `build/Set Recorder.app`. macOS may ask for microphone permission again after a rebuild.
- `./test.sh` runs all tests silently, in about 30 seconds. BlackHole and mixer tests are skipped if absent.

Real-time capture is in `Sources/CRealtime`, recording logic in `Sources/RecorderCore`, interface in `Sources/SetRecorder`.
