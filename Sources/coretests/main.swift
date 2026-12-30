import CRealtime
import CoreAudio
import CoreMIDI
import Foundation
import RecorderCore

// Silent tests. Run all: ./test.sh   One group: .build/debug/coretests <group>

func check(_ ok: Bool, _ what: String) {
    print(ok ? "  ok    \(what)" : "  FAIL  \(what)")
    if !ok { exit(1) }
}

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("coretests-\(getpid())")
try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

/// A different, repeatable 24-bit value for every frame and channel.
@inline(__always) func value(_ frame: Int, _ ch: Int) -> Int32 {
    var x = UInt64(truncatingIfNeeded: frame) &* 16 &+ UInt64(ch) &+ 1
    x = (x ^ (x >> 30)) &* 0xbf58_476d_1ce4_e5b9
    x = (x ^ (x >> 27)) &* 0x94d0_49bb_1331_11eb
    return Int32(truncatingIfNeeded: (x ^ (x >> 31)) & 0xff_ffff) - 8_388_608
}

/// Stands in for the mixer: calls the real IOProc with 12 channels of audio.
final class FakeXone {
    let session: CaptureSession
    var frame = 0
    let block: Int
    private let data: UnsafeMutablePointer<Float>
    init(_ s: CaptureSession, block: Int = 512) {
        session = s; self.block = block
        data = .allocate(capacity: block * 12)
    }
    deinit { data.deallocate() }
    func push(skipping gap: Int = 0) {
        frame += gap
        for i in 0..<block { for c in 0..<12 { data[i * 12 + c] = Float(value(frame + i, c)) / 8_388_608 } }
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 12, mDataByteSize: UInt32(block * 48), mData: data))
        var t = AudioTimeStamp()
        t.mSampleTime = Double(frame); t.mFlags = .sampleTimeValid
        var out = AudioBufferList()
        _ = rt_ioproc(0, &t, &list, &t, &out, &t, UnsafeMutableRawPointer(session.capture))
        frame += block
    }
    /// As fast as the writer can keep up.
    func push(blocks: Int) {
        for _ in 0..<blocks {
            while session.stats.framesCaptured - session.framesWritten > 1 << 19 { usleep(500) }
            push()
        }
    }
}

struct WAV {
    let data: Data; let riff: String; let rate: UInt32; let bits: UInt16; let channels: UInt16; let frames: Int
    init(_ url: URL) throws {
        let d = try Data(contentsOf: url, options: .alwaysMapped)
        func le<T: FixedWidthInteger>(_ at: Int, _: T.Type) -> T {
            d.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> T in T(littleEndian: b.loadUnaligned(fromByteOffset: at, as: T.self)) }
        }
        data = d
        riff = String(decoding: d[0..<4], as: UTF8.self)
        channels = le(58, UInt16.self); rate = le(60, UInt32.self); bits = le(70, UInt16.self)
        frames = (riff == "RF64" ? Int(le(28, UInt64.self)) : Int(le(76, UInt32.self))) / 6
    }
    /// True if frames from..<to hold exactly channels 11/12 starting at source frame `start`.
    func matches(start: Int, from: Int = 0, to: Int? = nil) -> Bool {
        data.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> Bool in
            for i in from..<(to ?? frames) {
                for c in 0..<2 {
                    let o = 80 + i * 6 + c * 3
                    let v = Int32(b[o]) | Int32(b[o + 1]) << 8 | Int32(Int8(bitPattern: b[o + 2])) << 16
                    if v != value(start + i, 10 + c) { return false }
                }
            }
            return true
        }
    }
}

func writer(_ url: URL, rate: Double = 44100, limit: UInt64 = UInt64(UInt32.max)) throws -> WAVWriter {
    try WAVWriter(store: FileStore(creating: url), sampleRate: rate, riffLimit: limit)
}

func shell(_ args: [String]) -> (Int32, String) {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = args
    p.standardOutput = pipe; p.standardError = pipe
    try! p.run()
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

func exact() throws {
    let url = tmp.appendingPathComponent("a.wav")
    let s = CaptureSession(left: 10, right: 11), x = FakeXone(s, block: 471)
    x.push(blocks: 20)
    usleep(100_000)
    let start = x.frame
    s.startRecording(to: try writer(url))
    x.push(blocks: 3000)
    let r = s.stopRecording()!
    let w = try WAV(url)
    check(w.riff == "RIFF" && w.rate == 44100 && w.bits == 24 && w.channels == 2, "header says 44.1 kHz, 24-bit, stereo")
    check(w.frames == 471 * 3000 && r.frames == UInt64(w.frames), "nothing missing at the start or end")
    check(w.matches(start: start), "every sample equals USB 11/12 exactly, left and right in order")
    check(r.lostFrames == 0 && r.error == nil, "take reported as clean")
    let (code, out) = shell(["afinfo", url.path])
    check(code == 0 && out.contains("44100 Hz") && out.contains("24-bit"), "macOS can open the file")
    s.shutdown()
}

func long() throws {
    // Four hours of audio. Heavy, so written to a store that verifies instead of using disk.
    final class Verify: ByteStore {
        var next: UInt64 = 80, good = true, header = [UInt8](), start = 0, checked = 0
        func write(_ b: UnsafeRawBufferPointer, at o: UInt64) {
            if o == 0 { header = Array(b); return }
            if o != next { good = false }
            // Check the first frame of each block: enough to catch any slip, repeat or gap.
            let f = Int(o - 80) / 6
            let v = Int32(b[0]) | Int32(b[1]) << 8 | Int32(Int8(bitPattern: b[2])) << 16
            if v != value(start + f, 10) { good = false }
            checked += 1
            next += UInt64(b.count)
        }
        func sync() {}
        func close(finalSize: UInt64) { if finalSize != next { good = false } }
    }
    let v = Verify(), s = CaptureSession(left: 10, right: 11), x = FakeXone(s, block: 4096)
    s.startRecording(to: try WAVWriter(store: v, sampleRate: 44100))
    let blocks = 4 * 3600 * 44100 / 4096
    x.push(blocks: blocks)
    let r = s.stopRecording()!
    check(r.frames == UInt64(blocks * 4096) && r.lostFrames == 0, "4 hours captured with no lost frames")
    check(v.good && v.checked > 1000, "4 hours in the right order")
    s.shutdown()
}

func large() throws {
    let url = tmp.appendingPathComponent("big.wav")
    let s = CaptureSession(left: 10, right: 11), x = FakeXone(s)
    s.startRecording(to: try writer(url, limit: 2_000_000)) // lowered from 4 GB
    x.push(blocks: 2000)
    _ = s.stopRecording()
    let w = try WAV(url)
    check(w.riff == "RF64" && w.frames == 2000 * 512 && w.matches(start: 0), "oversized file becomes a correct RF64")
    let (code, out) = shell(["ffprobe", "-v", "error", "-show_entries", "stream=duration_ts,sample_rate", url.path])
    if code == 127 { print("  skip  ffprobe not installed") }
    else { check(code == 0 && out.contains("duration_ts=\(2000 * 512)"), "ffmpeg reads its full length") }
    s.shutdown()
}

func disk() throws {
    final class Slow: ByteStore {
        let f: FileStore; var writes = 0
        init(_ u: URL) throws { f = try FileStore(creating: u) }
        func write(_ b: UnsafeRawBufferPointer, at o: UInt64) throws {
            writes += 1
            if writes == 10 { sleep(5) }
            try f.write(b, at: o)
        }
        func sync() throws { try f.sync() }
        func close(finalSize: UInt64) throws { try f.close(finalSize: finalSize) }
    }
    final class Full: ByteStore {
        let f: FileStore; init(_ u: URL) throws { f = try FileStore(creating: u) }
        func write(_ b: UnsafeRawBufferPointer, at o: UInt64) throws {
            if o + UInt64(b.count) > 1_000_000 {
                try f.write(UnsafeRawBufferPointer(rebasing: b[0..<100]), at: o) // partial, then full
                throw RecorderError("No space left on device")
            }
            try f.write(b, at: o)
        }
        func sync() throws { try f.sync() }
        func close(finalSize: UInt64) throws { try f.close(finalSize: finalSize) }
    }
    let a = tmp.appendingPathComponent("slow.wav")
    var s = CaptureSession(left: 10, right: 11), x = FakeXone(s)
    s.startRecording(to: try WAVWriter(store: Slow(a), sampleRate: 44100))
    let t0 = Date()
    while Date().timeIntervalSince(t0) < 7 { x.push(); usleep(10_000) } // roughly real time
    let r = s.stopRecording()!
    check(r.lostFrames == 0 && r.frames == UInt64(x.frame), "5-second disk freeze loses nothing")
    check(try WAV(a).matches(start: 0), "audio across the freeze is exact")
    s.shutdown()

    let b = tmp.appendingPathComponent("full.wav")
    s = CaptureSession(left: 10, right: 11); x = FakeXone(s)
    s.startRecording(to: try WAVWriter(store: Full(b), sampleRate: 44100))
    for _ in 0..<600 { x.push(); usleep(200) }
    usleep(200_000)
    check(s.writeFailed, "full disk is noticed")
    let q = s.stopRecording()!, w = try WAV(b)
    check(q.error != nil && w.frames > 0 && w.data.count == 80 + w.frames * 6 && w.matches(start: 0),
          "full disk keeps valid audio up to that point")
    s.shutdown()
}

func gaps() throws {
    var s = CaptureSession(left: 10, right: 11), x = FakeXone(s)
    x.push()
    s.startRecording(to: try writer(tmp.appendingPathComponent("gap.wav")))
    x.push(); x.push(skipping: 700); x.push()
    check(s.stopRecording()!.lostFrames == 700, "a 700-frame dropout is reported as exactly 700")
    s.shutdown()

    final class Stuck: ByteStore {
        func write(_ b: UnsafeRawBufferPointer, at o: UInt64) { if o > 0 { sleep(1) } }
        func sync() {}
        func close(finalSize: UInt64) {}
    }
    s = CaptureSession(left: 10, right: 11, capacityFrames: 4096); x = FakeXone(s)
    s.startRecording(to: try WAVWriter(store: Stuck(), sampleRate: 44100))
    for _ in 0..<40 { x.push(); usleep(5000) }
    check(s.stopRecording()!.lostFrames > 0, "an overflowing buffer is reported, not hidden")
    s.shutdown()
}

func crash() throws {
    let url = tmp.appendingPathComponent("crash.wav")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); p.arguments = ["crash-child", url.path]
    try p.run()
    sleep(6)
    kill(p.processIdentifier, SIGKILL)
    p.waitUntilExit()
    let w = try WAV(url)
    check(w.frames > 44100 * 3, "killed after 6 s: \(w.frames / 44100) s is playable")
    check(w.matches(start: 0), "the surviving audio is exact")
    check(shell(["afinfo", url.path]).0 == 0, "macOS can open it")
}

func crashChild(_ path: String) throws -> Never {
    let s = CaptureSession(left: 10, right: 11), x = FakeXone(s, block: 441)
    s.startRecording(to: try writer(URL(fileURLWithPath: path)))
    let t0 = Date()
    while true {
        while Double(x.frame) < Date().timeIntervalSince(t0) * 44100 { x.push() }
        usleep(5000)
    }
}

func unplug() throws {
    final class Fake: AudioInput {
        let session = CaptureSession(left: 10, right: 11); let sampleRate: Double
        var isHealthy = true; let bitDepth = 32, bestBitDepth = 32
        lazy var x = FakeXone(session)
        init(_ r: Double) { sampleRate = r }
        func close() { session.shutdown() }
    }
    var plugged: Fake? = Fake(44100), free: Int64 = 100_000_000_000
    let dir = tmp.appendingPathComponent("sets")
    let r = Recorder(folder: dir, freeBytes: { free }, openInput: { plugged })
    r.checkHealth(); r.record()
    let first = plugged!
    first.x.push(blocks: 100)
    first.isHealthy = false; plugged = nil
    r.checkHealth()
    check(!r.isWriting && r.wantsRecording && r.problem != nil, "unplugging saves the file and warns")
    check(try WAV(r.files[0]).matches(start: 0) && WAV(r.files[0]).frames == 51200, "audio before the unplug is complete")
    r.checkHealth()
    plugged = Fake(48000)
    r.checkHealth()
    check(r.isWriting && r.files.count == 2, "reconnecting resumes in a new file")
    plugged!.x.push(blocks: 50)
    free = 1000
    r.checkHealth()
    check(!r.wantsRecording && !r.isWriting, "low disk space stops and saves")
    check(try WAV(r.files[1]).rate == 48000 && WAV(r.files[1]).frames == 25600, "second file is complete at its new rate")
    r.record()
    check(!r.wantsRecording && r.problem != nil, "won't start without disk space")
    free = 100_000_000_000
    r.record(); plugged!.x.push(blocks: 10)
    plugged = nil // the stalled input can't be reopened
    for _ in 0..<5 { r.checkHealth() }
    check(!r.isWriting && r.wantsRecording && r.problem != nil, "a silent stall counts as an interruption")
    check(try WAV(r.files[0]).frames == 5120, "audio before the stall is complete")
    r.stop()
    check(!r.isWriting, "stop works while interrupted")
}

func blackhole() throws {
    guard let d = AudioDevice.named("BlackHole 2ch") else { print("  skip  BlackHole not installed"); return }
    guard !d.isInUse else { print("  skip  BlackHole is in use by another app"); return }
    var pos = 0
    var play: AudioDeviceIOProcID?
    AudioDeviceCreateIOProcIDWithBlock(&play, d.id, nil) { _, _, _, out, _ in
        let b = UnsafeMutableAudioBufferListPointer(out)[0]
        let p = b.mData!.assumingMemoryBound(to: Float.self), n = Int(b.mDataByteSize) / 8
        for i in 0..<n { p[i * 2] = Float(value(pos + i, 10)) / 8_388_608; p[i * 2 + 1] = Float(value(pos + i, 11)) / 8_388_608 }
        pos += n
    }
    AudioDeviceStart(d.id, play)
    defer { AudioDeviceStop(d.id, play); AudioDeviceDestroyIOProcID(d.id, play!) }
    let input = try LiveInput(device: d, left: 0, right: 1, layout: .xone96)
    defer { input.close() }
    sleep(1)
    let url = tmp.appendingPathComponent("bh.wav")
    input.session.startRecording(to: try writer(url, rate: input.sampleRate))
    sleep(10)
    let r = input.session.stopRecording()!, w = try WAV(url)
    let peak = input.session.takePeaks()
    if peak.left == 0 { print("  skip  macOS gave us silence: this terminal has no microphone permission"); return }
    check(abs(Double(r.frames) / input.sampleRate - 10) < 0.3 && r.lostFrames == 0, "10 s through Core Audio, nothing lost")
    let start = (0..<Int(input.sampleRate * 5)).first { w.matches(start: $0, to: 8) }
    check(start != nil && w.matches(start: start!), "bit-for-bit identical after Core Audio")
}

func xone() throws {
    guard let d = AudioDevice.xone96() else { print("  skip  Xone:96 not connected"); return }
    print("  info  \(d.name): \(d.sampleRate) Hz, \(d.bitDepth)-bit now, \(d.bestBitDepth)-bit available, in use: \(d.isInUse)")
    let input = try LiveInput(device: d, profile: .xone96)
    defer { input.close() }
    sleep(1); _ = input.session.takePeaks()
    let url = tmp.appendingPathComponent("xone.wav")
    input.session.startRecording(to: try writer(url, rate: input.sampleRate))
    sleep(5)
    let r = input.session.stopRecording()!, p = input.session.takePeaks()
    check(abs(Double(r.frames) / input.sampleRate - 5) < 0.3 && r.lostFrames == 0, "5 s from the real mixer, nothing lost")
    let m = input.meters?.snapshot()
    check(m != nil && m!.master.count >= 50, "meters run alongside the recording on the real mixer")
    for (i, ch) in (m?.channels ?? []).enumerated() {
        print("  info  CH \(i + 1): peak \(Level.db(ch.level)) dBFS, max loudness \(ch.maxLoudness.map { String(format: "%.1f LUFS", $0) } ?? "none")")
    }
    print("  info  peak on 11/12: \(20 * log10(max(p.left, 1e-9))) / \(20 * log10(max(p.right, 1e-9))) dBFS")
}

final class FakeInput: AudioInput {
    let session: CaptureSession; let sampleRate: Double = 44100
    var isHealthy = true; let bitDepth = 32, bestBitDepth = 32
    lazy var x = FakeXone(session)
    init(isValid: (() -> Bool)? = nil) { session = CaptureSession(left: 10, right: 11, isValid: isValid) }
    func close() { session.shutdown() }
}

/// One callback carrying `channels` channels, all at `level`.
func push(_ s: CaptureSession, channels: Int, level: Float = 0.5) {
    var samples = [Float](repeating: level, count: 512 * channels)
    samples.withUnsafeMutableBytes { b in
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: UInt32(channels), mDataByteSize: UInt32(b.count), mData: b.baseAddress))
        var t = AudioTimeStamp(), out = AudioBufferList()
        _ = rt_ioproc(0, &t, &list, &t, &out, &t, UnsafeMutableRawPointer(s.capture))
    }
}

func health() throws {
    let dir = tmp.appendingPathComponent("health")
    func onDisk() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: dir.path).count) ?? 0 }
    var opened: [FakeInput] = []
    var r = Recorder(folder: dir, freeBytes: { 100_000_000_000 }, openInput: { opened.append(FakeInput()); return opened.last })
    r.checkHealth(); r.record()
    for _ in 0..<60 { r.checkHealth() }
    check(opened.count > 10 && onDisk() == 0 && r.files.isEmpty, "a silent mixer leaves no empty files")
    check((r.problem ?? "").split(separator: "\n").count == 1 && r.wantsRecording, "and the warning doesn't grow")
    opened.last!.x.push(blocks: 1)
    r.checkHealth()
    check(r.isWriting, "recording resumes once audio arrives")
    opened.last!.x.push(blocks: 10)
    for _ in 0..<4 { push(opened.last!.session, channels: 8); r.checkHealth() }
    check(!r.isWriting && r.files.count == 1, "losing channels 11/12 counts as an interruption")
    r.stop()

    var attempts = 0
    r = Recorder(folder: dir, freeBytes: { 100_000_000_000 }, openInput: {
        attempts += 1
        if attempts == 1 { throw RecorderError("isn't ready") }
        return FakeInput()
    })
    r.checkHealth()
    check(r.problem == "isn't ready", "a failed connection is reported")
    r.checkHealth()
    check(r.problem == nil, "and forgotten once connected")

    var current = FakeInput()
    r = Recorder(folder: dir, freeBytes: { 100_000_000_000 }, openInput: { current })
    r.checkHealth()
    push(current.session, channels: 12, level: 1)
    r.record()
    check(r.clippedSamples == 0, "clipping before Record is ignored")
    push(current.session, channels: 12)
    current.isHealthy = false
    let old = current
    r.checkHealth() // reopens the same dead input once
    current = FakeInput()
    r.checkHealth(); r.checkHealth()
    check(old !== current && r.isWriting, "reconnected")
    push(current.session, channels: 12, level: 1)
    check(r.clippedSamples == 1024, "clipping after a reconnect is counted")
    r.stop()
    check(r.clippedSamples == 1024, "and kept after Stop")

    var valid = true
    let lock = NSLock()
    let s = CaptureSession(left: 10, right: 11) { lock.lock(); defer { lock.unlock() }; return valid }
    push(s, channels: 12)
    lock.lock(); valid = false; lock.unlock()
    usleep(200_000)
    push(s, channels: 12)
    check(s.isHalted && s.stats.framesCaptured == 512, "no audio is accepted after the sample rate changes")
    s.shutdown()

    let link = tmp.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/dev"))
    check(Library.freeBytes(at: link.appendingPathComponent("missing")) < 1_000_000_000
          && Library.freeBytes(at: tmp.appendingPathComponent("a/b")) > 0, "free space is read from the folder's own drive")
}

func slowstop() throws {
    final class Slow: ByteStore {
        func write(_ b: UnsafeRawBufferPointer, at o: UInt64) { usleep(200_000) }
        func sync() {}
        func close(finalSize: UInt64) {}
    }
    let s = CaptureSession(left: 10, right: 11, capacityFrames: 1 << 16)
    s.startRecording(to: try WAVWriter(store: Slow(), sampleRate: 44100))
    let quit = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        // Several times faster than the store, even in a slow debug build.
        while quit.wait(timeout: .now()) == .timedOut { push(s, channels: 12); usleep(1000) }
        done.signal()
    }
    sleep(2)
    let t0 = Date()
    let r = s.stopRecording()!
    check(Date().timeIntervalSince(t0) < 3, "Stop returns while the mixer outpaces the disk")
    check(r.lostFrames > 0 && r.frames > 0, "and the overflow is reported")
    quit.signal()
    done.wait()
    s.shutdown()
}

func failedstart() throws {
    let dir = tmp.appendingPathComponent("failed")
    let input = FakeInput()
    let r = Recorder(folder: dir, freeBytes: { 100_000_000_000 }, openInput: { input })
    signal(SIGXFSZ, SIG_IGN)
    var old = rlimit(), none = rlimit()
    getrlimit(RLIMIT_FSIZE, &old)
    none = old; none.rlim_cur = 0 // files can be created but not written
    fflush(stdout)
    setrlimit(RLIMIT_FSIZE, &none)
    r.record()
    setrlimit(RLIMIT_FSIZE, &old)
    check(!r.wantsRecording && r.problem != nil, "a header that can't be written is reported")
    check(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty, "and leaves no broken file")
    r.shutdown()
}

func lifecycle() throws {
    weak var last: CaptureSession?
    for i in 0..<50 {
        try autoreleasepool {
            let s = CaptureSession(left: 10, right: 11)
            last = s
            s.startRecording(to: try writer(tmp.appendingPathComponent("l\(i).wav")))
            push(s, channels: 12)
            _ = s.stopRecording()
            s.shutdown(); s.shutdown()
            _ = s.stats
        }
    }
    usleep(300_000)
    check(last == nil, "50 sessions opened and closed, buffers released, double shutdown is safe")
}

func close(_ a: Double?, _ b: Double, within: Double = 0.1) -> Bool { a.map { abs($0 - b) <= within } ?? false }

/// Interleaved stereo sine, same on both sides. `db` is its peak in dBFS.
func sine(_ hz: Double, db: Double, seconds: Double, rate: Double) -> [Float] {
    let a = pow(10, db / 20)
    var out = [Float](repeating: 0, count: Int(seconds * rate) * 2)
    for i in 0..<out.count / 2 {
        let v = Float(a * sin(2 * .pi * hz * Double(i) / rate))
        out[2 * i] = v; out[2 * i + 1] = v
    }
    return out
}

func measure(_ m: inout ChannelMeter, _ s: [Float]) { s.withUnsafeBufferPointer { m.process($0) } }

func loudness() throws {
    // The coefficients published in ITU-R BS.1770 for 48 kHz.
    let k = Biquad.kWeighting(sampleRate: 48000)
    let got = [k.shelf.b0, k.shelf.b1, k.shelf.b2, k.shelf.a1, k.shelf.a2, k.highPass.a1, k.highPass.a2]
    let want = [1.53512485958697, -2.69169618940638, 1.19839281085285, -1.69065929318241, 0.73248077421585,
                -1.99004745483398, 0.99007225036621]
    check(zip(got, want).allSatisfy { abs($0 - $1) < 1e-8 }, "K-weighting matches the published BS.1770 filters")

    for rate in [44100.0, 48000, 96000] {
        // EBU Tech 3341 cases 1 and 2: a stereo 1 kHz sine at -23 / -33 dBFS reads -23 / -33 LUFS.
        for level in [-23.0, -33] {
            var m = ChannelMeter(sampleRate: rate)
            measure(&m, sine(1000, db: level, seconds: 5, rate: rate))
            check(close(m.reading.now, level) && close(m.reading.maxLoudness, level),
                  "EBU sine at \(Int(level)) dBFS, \(rate / 1000) kHz: \(String(format: "%.2f", m.reading.now ?? 0)) LUFS")
        }
        // EBU Tech 3341 case 9: alternating 1.34 s at -20 and 1.66 s at -30 holds -23 LUFS short-term.
        var m = ChannelMeter(sampleRate: rate)
        let cycle = sine(1000, db: -20, seconds: 1.34, rate: rate) + sine(1000, db: -30, seconds: 1.66, rate: rate)
        for _ in 0..<5 { measure(&m, cycle) }
        check(close(m.reading.now, -23) && close(m.reading.maxLoudness, -23), "EBU 3-second window case at \(rate / 1000) kHz")
    }

    var m = ChannelMeter(sampleRate: 44100)
    measure(&m, [Float](repeating: 0, count: 44100 * 2 * 5))
    check(m.reading.maxPeak == nil && m.reading.maxLoudness == nil, "silence gives no reading")
    var one = sine(1000, db: -12, seconds: 2.9, rate: 44100)
    one[1001] = -0.75
    measure(&m, one)
    check(m.reading.maxPeak == 0.75 && m.reading.maxLoudness == nil, "max peak is exact, loudness waits for 3 s")
    measure(&m, sine(1000, db: -12, seconds: 1, rate: 44100))
    check(close(m.reading.maxLoudness, -12, within: 0.3), "leading silence doesn't drag the loudness down")
    measure(&m, [Float](repeating: 0, count: 44100 * 2 * 9))
    check(m.reading.maxLoudness != nil, "maximums survive 9 s of silence")
    measure(&m, [Float](repeating: 0, count: 44100 * 2 * 2))
    check(m.reading.maxPeak == nil && m.reading.maxLoudness == nil, "and reset after 10 s, ready for the next track")

    // The same audio through ffmpeg's independent meter.
    var seed: UInt64 = 1
    var mix = sine(70, db: -9, seconds: 12, rate: 44100)
    let hats = sine(9000, db: -18, seconds: 12, rate: 44100)
    for i in mix.indices {
        seed = seed &* 6364136223846793005 &+ 1
        let envelope: Float = (i / 2 / 44100) % 5 < 2 ? 0.4 : 1
        mix[i] = (mix[i] + hats[i] + (Float(seed >> 40) / 16_777_216 - 0.5) * 0.2) * envelope
    }
    var own = ChannelMeter(sampleRate: 44100)
    measure(&own, mix)
    let raw = tmp.appendingPathComponent("mix.f32")
    try mix.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: raw)
    let (code, out) = shell(["ffmpeg", "-nostats", "-f", "f32le", "-ar", "44100", "-ac", "2", "-i", raw.path,
                             "-af", "ebur128", "-f", "null", "-"])
    if code == 127 { print("  skip  ffmpeg not installed") } else {
        let theirs = out.split(separator: "\n").compactMap { line -> Double? in
            guard line.contains("TARGET:"), let r = line.range(of: " S:") else { return nil }
            return Double(line[r.upperBound...].split(separator: " ").first ?? "")
        }.filter { $0 > -100 }.max()
        check(theirs != nil && close(own.reading.maxLoudness, theirs!, within: 0.2),
              "agrees with ffmpeg: \(String(format: "%.2f", own.reading.maxLoudness ?? 0)) vs \(theirs ?? 0) LUFS")
    }
}

func compare() throws {
    func r(_ l: Double?, _ p: Float? = 0.5) -> ChannelMeter.Reading { .init(maxPeak: p, maxLoudness: l) }
    check(Comparison.of([r(-9), r(-15), r(-9.2), r(nil, nil)])
            == [.loudest, .quieter(than: 0, db: 6), .matches(0), .noSignal], "channels are compared with the loudest one")
    check(Comparison.of([r(nil), r(-20), r(nil, nil), r(nil, nil)])
            == [.listening, .loudest, .noSignal, .noSignal], "a channel heard under 3 s isn't judged yet")
}

/// Repeatable audio with the character of a track: a beat, a bass line, hats, noise and a
/// quiet passage, in proportions that differ with `seed`. Left and right differ too.
func track(seed: Int, seconds: Double, rate: Double) -> [Float] {
    var x = UInt64(seed + 1) &* 0x9E37_79B9_7F4A_7C15
    func random() -> Double { // 0..<1
        x ^= x << 13; x ^= x >> 7; x ^= x << 17
        return Double(x >> 11) / 9_007_199_254_740_992
    }
    let kick = 0.1 + 0.3 * random(), bass = 0.02 + 0.2 * random(), hat = 0.01 + 0.15 * random(), hiss = 0.1 * random()
    let note = 40 + 80 * random(), tone = 300 + 9000 * random(), beat = 60 / (90 + 80 * random()), width = random()
    let quietFrom = seconds * 0.5 * random(), quietTo = quietFrom + 2 + 3 * random(), quiet = 0.1 + 0.5 * random()
    var out = [Float](repeating: 0, count: Int(seconds * rate) * 2)
    for i in 0..<out.count / 2 {
        let t = Double(i) / rate, p = t.truncatingRemainder(dividingBy: beat)
        let common = kick * exp(-p * 12) * sin(2 * .pi * 55 * p) + bass * sin(2 * .pi * note * t)
        let side = hat * exp(-p * 30) * sin(2 * .pi * tone * t)
        let e = t >= quietFrom && t < quietTo ? quiet : 1
        out[2 * i] = Float(e * (common + side + hiss * (random() - 0.5)))
        out[2 * i + 1] = Float(e * (common + side * width + hiss * (random() - 0.5)))
    }
    return out
}

func loudest(_ s: [Float], rate: Double) -> Double? {
    var m = ChannelMeter(sampleRate: rate)
    measure(&m, s)
    return m.reading.maxLoudness
}

/// ffmpeg's loudest 3 seconds, to three decimals. Nil if it isn't installed.
func ffmpegLoudest(_ s: [Float], rate: Double) throws -> Double? {
    let raw = tmp.appendingPathComponent("\(UUID().uuidString).f32")
    defer { try? FileManager.default.removeItem(at: raw) }
    try s.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: raw)
    let (code, out) = shell(["ffmpeg", "-nostats", "-f", "f32le", "-ar", "\(Int(rate))", "-ac", "2", "-i", raw.path, "-af",
                             "ebur128=metadata=1,ametadata=mode=print:key=lavfi.r128.S:file=-", "-f", "null", "-"])
    if code == 127 { return nil }
    let all = out.split(separator: "\n").compactMap { $0.hasPrefix("lavfi.r128.S=") ? Double($0.dropFirst(13)) : nil }
    check(code == 0 && !all.isEmpty, "ffmpeg measured the audio")
    return all.max()
}

/// The "x dB quieter than CH n" figures, from audio to answer.
func difference() throws {
    // The same track turned down by a known amount reads quieter by exactly that amount.
    for rate in [44100.0, 48000, 96000] {
        let full = track(seed: 1, seconds: 8, rate: rate), reference = loudest(full, rate: rate)
        var worst = 0.0
        for db in [0.5, 1, 2.5, 3, 6, 7.3, 12, 20, 30] {
            let turned = full.map { $0 * Float(pow(10, -db / 20)) }
            let c = Comparison.of([.init(maxPeak: 1, maxLoudness: loudest(turned, rate: rate)), .init(maxPeak: 1, maxLoudness: reference)])
            guard case .quieter(1, let got) = c[0], c[1] == .loudest else {
                if db == 0.5, c[0] == .matches(1) { continue } // right on the line
                check(false, "\(db) dB down is quieter"); return
            }
            worst = max(worst, abs(got - db))
        }
        check(worst < 0.001, "known gain changes read back at \(rate / 1000) kHz, worst error \(String(format: "%.5f", worst)) dB")
    }

    // Different tracks: every pair against ffmpeg's meter.
    for rate in [44100.0, 48000] {
        let tracks = (0..<10).map { track(seed: $0, seconds: 14, rate: rate) }
        let own = tracks.map { loudest($0, rate: rate)! }
        let theirs = try tracks.compactMap { try ffmpegLoudest($0, rate: rate) }
        if theirs.isEmpty { print("  skip  ffmpeg not installed"); break }
        var worst = 0.0, widest = 0.0
        for a in own.indices { for b in own.indices where a != b {
            worst = max(worst, abs((own[a] - own[b]) - (theirs[a] - theirs[b])))
            widest = max(widest, theirs[a] - theirs[b])
        } }
        check(worst < 0.05 && widest > 3, "45 pairs of tracks up to \(String(format: "%.1f", widest)) dB apart agree with ffmpeg at \(rate / 1000) kHz, worst error \(String(format: "%.3f", worst)) dB")
    }

    // Four different tracks at once through the real audio callback, starting at different times.
    let rate = 44100.0
    func play(_ four: [[Float]]) -> [ChannelMeter.Reading] {
        let bank = MeterBank(sampleRate: rate, layout: .xone96)
        defer { bank.shutdown() }
        let block = 512, frames = four[0].count / 2
        var samples = [Float](repeating: 0, count: block * 12)
        for start in stride(from: 0, to: frames - block, by: block) {
            for i in 0..<block {
                for c in 0..<8 { samples[i * 12 + c] = four[c / 2][(start + i) * 2 + c % 2] }
                for c in 8..<12 { samples[i * 12 + c] = 0.9 } // loud master, which must not count
            }
            samples.withUnsafeMutableBytes { b in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 12, mDataByteSize: UInt32(b.count), mData: b.baseAddress))
                var t = AudioTimeStamp(), out = AudioBufferList()
                t.mSampleTime = Double(start); t.mFlags = .sampleTimeValid
                for capture in bank.captures { _ = rt_ioproc(0, &t, &list, &t, &out, &t, UnsafeMutableRawPointer(capture)) }
            }
            if start / block % 200 == 199 { settle(bank) }
        }
        settle(bank)
        for capture in bank.captures { check(rt_stats(capture).framesDropped == 0, "no audio lost on the way to the meter") }
        return bank.snapshot().channels
    }
    func gaps(_ c: [Comparison]) -> (top: Int, db: [Double])? {
        guard let top = c.firstIndex(of: .loudest) else { return nil }
        var db = [Double](repeating: 0, count: c.count)
        for (i, v) in c.enumerated() where i != top {
            switch v {
            case .quieter(top, let d): db[i] = d
            case .matches(top): db[i] = 0
            default: return nil
            }
        }
        return (top, db)
    }
    var four = (0..<4).map { track(seed: 20 + $0, seconds: 12, rate: rate) }
    for (i, db) in [-9.0, -2, 0, -5].enumerated() {
        let late = i * 7001 * 2 // starts later than the others, off the meter's 100 ms grid
        four[i] = [Float](repeating: 0, count: late) + four[i].dropLast(late).map { $0 * Float(pow(10, db / 20)) }
    }
    let first = play(four)
    guard let g = gaps(Comparison.of(first)) else { check(false, "all four channels are judged"); return }
    let theirs = try four.compactMap { try ffmpegLoudest($0, rate: rate) }
    if theirs.count == 4 {
        let top = theirs.max()!
        check(theirs[g.top] == top, "the channel called loudest is the loudest by ffmpeg's meter")
        let errors = zip(g.db, theirs).map { $0 == 0 ? max(0, top - $1 - 0.5) : abs($0 - (top - $1)) }
        check(errors.max()! < 0.05, "gaps \(g.db.map { String(format: "%.1f", $0) }) agree with ffmpeg end to end, worst error \(String(format: "%.3f", errors.max()!)) dB")
    }
    // Following the advice must work: add the gap as gain and the channels match.
    for i in 0..<4 { four[i] = four[i].map { $0 * Float(pow(10, g.db[i] / 20)) } }
    let after = play(four).compactMap(\.maxLoudness)
    check(after.count == 4 && after.max()! - after.min()! < 0.5, "raising each channel by its gap makes all four match, within \(String(format: "%.3f", after.max()! - after.min()!)) dB")

    // The edge of "matches", and which channel is named.
    func r(_ l: Double) -> ChannelMeter.Reading { .init(maxPeak: 0.5, maxLoudness: l) }
    check(Comparison.of([r(-10.49), r(-10.5), r(-14), r(-10)])
            == [.matches(3), .quieter(than: 3, db: 0.5), .quieter(than: 3, db: 4), .loudest], "under 0.5 dB counts as a match, and the right channel is named")
}

/// Following along: quick first answers, and a new track recognised by ear.
func live() throws {
    func quiet(_ s: Double, _ rate: Double) -> [Float] { [Float](repeating: 0.0001, count: Int(s * rate) * 2) } // an idle input's noise
    for rate in [44100.0, 48000] {
        func tone(_ db: Double, _ s: Double) -> [Float] { sine(1000, db: db, seconds: s, rate: rate) }
        var m = ChannelMeter(sampleRate: rate)
        measure(&m, quiet(1, rate)); measure(&m, tone(-8, 0.85))
        check(m.reading.loudness == nil, "nothing is claimed before a second of sound")
        measure(&m, tone(-8, 0.35))
        check(m.reading.isEstimate && close(m.reading.loudness, -8, within: 0.5), "then there's an estimate")
        measure(&m, tone(-8, 3))
        check(!m.reading.isEstimate && close(m.reading.maxLoudness, -8, within: 0.05), "which 3 seconds make exact")
        measure(&m, tone(-20, 3.2))
        check(close(m.reading.now, -20) && close(m.reading.maxLoudness, -8, within: 0.05), "now follows the music, the maximum stays")
        measure(&m, quiet(1.92, rate)); measure(&m, tone(-20, 0.1)) // a bar at 125 BPM
        check(close(m.reading.maxLoudness, -8, within: 0.05), "a silent bar in a track changes nothing")
        measure(&m, quiet(2.2, rate))
        check(close(m.reading.maxLoudness, -8, within: 0.05) && m.reading.now == nil, "stopping keeps the maximum on show")
        measure(&m, tone(-16, 0.2))
        check(m.reading.maxLoudness == nil && close(m.reading.maxPeak.map { Double(Level.db($0)) }, -16), "the next track starts afresh")
        measure(&m, quiet(0.5, rate))
        check(m.reading.loudness == nil, "and a tap on cue isn't judged")
        measure(&m, quiet(3, rate))
        check(m.reading.loudness == nil, "nor is it after a while")
        measure(&m, tone(-16, 8))
        check(close(m.reading.maxLoudness, -16, within: 0.05), "the new reading is the new track's alone: \(String(format: "%.2f", m.reading.maxLoudness ?? 0)) LUFS")
        // By hand, at a moment that isn't on the 100 ms grid.
        measure(&m, tone(-8, 0.05)); m.reset(); measure(&m, tone(-16, 5))
        check(close(m.reading.maxLoudness, -16, within: 0.05) && close(m.reading.maxPeak.map { Double(Level.db($0)) }, -16, within: 0.05),
              "the Reset button leaves nothing of the old sound behind")
        var mix = ChannelMeter(sampleRate: rate, resetsOnSilence: false)
        measure(&mix, tone(-8, 4)); measure(&mix, quiet(15, rate)); measure(&mix, tone(-16, 4))
        check(close(mix.reading.maxLoudness, -8, within: 0.05), "the meter for the whole mix never starts afresh")
    }
    let c = Comparison.of([.init(maxPeak: 0.5, maxLoudness: -8), .init(maxPeak: 0.5, now: -12), .init(maxPeak: 0.5)])
    check(c == [.loudest, .quieter(than: 0, db: 4), .listening], "an estimate is compared too")

    // How good the early estimate is, on music-like audio.
    var worst = 0.0
    for seed in 0..<20 {
        let s = track(seed: seed, seconds: 3, rate: 44100)
        var m = ChannelMeter(sampleRate: 44100)
        measure(&m, Array(s[..<(44100 * 2)]))
        let early = m.reading.loudness!
        measure(&m, Array(s[(44100 * 2)...]))
        worst = max(worst, abs(early - m.reading.maxLoudness!))
    }
    print("  info  after 1 s the estimate is within \(String(format: "%.1f", worst)) dB of the 3 s figure")
}

func bands() throws {
    for (hz, name) in [(60.0, "low"), (900, "mid"), (9000, "high")] {
        var m = BandMeter(sampleRate: 44100)
        let b = sine(hz, db: -6, seconds: 1, rate: 44100).withUnsafeBufferPointer { m.process($0) }.last!
        let all = ["low": Level.db(b.low), "mid": Level.db(b.mid), "high": Level.db(b.high)]
        check(abs(all[name]! + 6) < 0.5 && all.filter { $0.key != name }.allSatisfy { $0.value < -20 },
              "\(Int(hz)) Hz shows up in the \(name) band only")
    }
}

/// One callback of 12 channels, each pair at its own constant-amplitude square wave.
func push12(_ bank: MeterBank, levels: [Float], blocks: Int) {
    var samples = [Float](repeating: 0, count: 441 * 12)
    for i in 0..<441 { for c in 0..<12 { samples[i * 12 + c] = (i / 22 % 2 == 0 ? 1 : -1) * levels[c / 2] } }
    for n in 0..<blocks {
        samples.withUnsafeMutableBytes { b in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 12, mDataByteSize: UInt32(b.count), mData: b.baseAddress))
            var t = AudioTimeStamp(), out = AudioBufferList()
            for capture in bank.captures { _ = rt_ioproc(0, &t, &list, &t, &out, &t, UnsafeMutableRawPointer(capture)) }
        }
        if n % 100 == 99 { settle(bank) }
    }
    settle(bank)
}

/// Waits until the meters have caught up, however slow the build.
func settle(_ bank: MeterBank) {
    var last = bank.snapshot()
    var same = 0
    while same < 3 {
        usleep(100_000)
        let now = bank.snapshot()
        same = now == last ? same + 1 : 0
        last = now
    }
}

func meterbank() throws {
    weak var gone: MeterBank?
    autoreleasepool {
        let bank = MeterBank(sampleRate: 44100, layout: .xone96)
        gone = bank
        //            CH1  CH2   CH3  CH4   9/10  master
        push12(bank, levels: [0.5, 0.25, 0, 0.125, 0.9, 0.8], blocks: 400)
        var s = bank.snapshot()
        check(s.channels.map(\.maxPeak) == [0.5, 0.25, nil, 0.125], "each mixer channel reads its own USB pair")
        check(s.master.count == 40 && close(s.headroom.map(Double.init), 1.94, within: 0.01) && bank.takeClips().isEmpty,
              "master reads 11/12 and reports the room left")
        let c = Comparison.of(s.channels)
        check(c[0] == .loudest && c[2] == .noSignal, "comparison uses the channels only, not the louder master")
        if case .quieter(0, let db) = c[1] { check(abs(db - 6.02) < 0.1, "half the level reads 6 dB quieter") }
        else { check(false, "half the level reads 6 dB quieter") }
        push12(bank, levels: [0, 0, 0, 0, 0, 1], blocks: 20)
        s = bank.snapshot()
        check(!bank.takeClips().isEmpty && bank.takeClips().isEmpty && s.headroom == 0, "clipping on the master is noted, and handed over once")
        bank.reset(channel: 0)
        check(bank.snapshot().channels[0].maxPeak == nil && bank.snapshot().channels[1].maxPeak == 0.25, "one channel resets alone")
        bank.resetAll()
        check(bank.snapshot().channels.allSatisfy { $0.maxPeak == nil }, "reset all clears the channels")
        push12(bank, levels: [0, 0, 0, 0, 0, 0.1], blocks: 3100)
        check(bank.snapshot().master.count == MeterBank.historyBlocks, "history stays at 30 s")
        bank.resetMix()
        push12(bank, levels: [0, 0, 0, 0, 0, 0.5], blocks: 400)
        let loud = bank.snapshot().mix
        push12(bank, levels: [0, 0, 0, 0, 0, 0], blocks: 1200) // well over 10 s of silence
        push12(bank, levels: [0, 0, 0, 0, 0, 0.1], blocks: 400)
        check(loud.maxLoudness != nil && bank.snapshot().mix.maxLoudness == loud.maxLoudness && bank.snapshot().mix.maxPeak == 0.5,
              "the mix maximum survives silence and quieter parts")
        bank.resetAll()
        check(bank.snapshot().mix.maxPeak == 0.5, "resetting the channels leaves it")
        var mix = MixPeak()
        mix.take(.init(maxPeak: 0.5, maxLoudness: -8), at: 100)
        mix.take(.init(maxPeak: 0.4, maxLoudness: -10), at: 200)
        mix.take(.init(), at: 300) // fresh meters after a reconnect
        check(mix.loudness == -8 && mix.loudnessAt == 100 && mix.peak == 0.5, "and a reconnect, with its time")
        check(mix.summary == "Loudest -8.0 LUFS at 01:40, peak -6.0 dB", "and reads well in the tracklist")
        bank.shutdown(); bank.shutdown()
    }
    usleep(200_000)
    check(gone == nil, "meters are released, double shutdown is safe")
}

/// How much processor time the analysis needs. Not a pass/fail on exact numbers.
func meterspeed() throws {
    let audio = sine(440, db: -10, seconds: 60, rate: 44100)
    var channels = (0..<4).map { _ in ChannelMeter(sampleRate: 44100) }
    var bands = BandMeter(sampleRate: 44100)
    let start = clock()
    audio.withUnsafeBufferPointer { all in
        for at in stride(from: 0, to: all.count, by: 8192) {
            let part = UnsafeBufferPointer(rebasing: all[at..<min(at + 8192, all.count)])
            for i in 0..<4 { channels[i].process(part) }
            _ = bands.process(part)
        }
    }
    let share = Double(clock() - start) / Double(CLOCKS_PER_SEC) / 60 * 100
    check(share < 10, "analysis of 4 channels + master uses \(String(format: "%.2f", share))% of one core")
}

func profiles() throws {
    let x = MixerProfile.xone96
    check(x.master == StereoPair(10, 11) && x.channels.compactMap { $0?.left } == [0, 2, 4, 6] && x.inputsNeeded == 12,
          "Xone:96 records 11/12 and meters channels on 1-8")
    for free in 0..<4 {
        let d = MixerProfile.djm900nxs(recordChannel: free)
        check(d.master == StereoPair(UInt32(free * 2), UInt32(free * 2 + 1)) && d.channels[free] == nil
              && d.channels.compactMap { $0 }.count == 3 && !d.channels.contains(d.master),
              "DJM recording on CH\(free + 1)'s feed meters the other three")
    }
    let d = MixerProfile.djm900nxs(recordChannel: 9)
    check(d.channels[3] == nil && d.inputsNeeded == 8, "an impossible saved choice falls back safely")
    check(d.matches(deviceName: "DJM-900nexus") && d.matches(deviceName: "DJM-900NXS")
          && !d.matches(deviceName: "DJM-900NXS2") && !d.matches(deviceName: "XONE 96 USB 1") && !x.matches(deviceName: "DJM-900nexus"),
          "each profile picks only its own mixer, not the nexus 2")
    check(MixerProfile.Model.djm900nxs.menuName == "DJM-900 nexus (exp)" && MixerProfile.Model.xone96.menuName == "Xone:96",
          "only the untried mixer is marked experimental")
    check(x.masterName == "Master" && d.masterName == "REC OUT" && x.needsPlainUSB && !d.needsPlainUSB
          && x.recordChannel == nil && d.recordChannel == 3 && x.setupHint == nil && x.controlsHint == nil,
          "each mixer has its own wording and setup")
    check(MixerProfile.djm900nxs(recordChannel: 1).setupHint?.contains("set CH1, CH3, CH4 to their Timecode input") == true
          && MixerProfile.djm900nxs(recordChannel: 1).setupHint?.contains("CH2 to REC OUT") == true,
          "setup instructions follow the chosen feed")
    // Holds for every mixer, including ones added later.
    for model in MixerProfile.Model.allCases {
        for choice in 0..<4 {
            let p = MixerProfile.of(model, recordChannel: choice)
            let pairs = p.channels.compactMap { $0 } + [p.master]
            let inputs = pairs.flatMap { [$0.left, $0.right] }
            check(p.model == model && p.channels.count == 4 && Set(inputs).count == inputs.count
                  && inputs.allSatisfy { Int($0) < p.inputsNeeded }
                  && (p.recordChannel.map { $0 == choice && p.channels[$0] == nil } ?? true)
                  && p.reportsControls == (p.controlsHint != nil),
                  "\(model.name), choice \(choice + 1): the profile is its own and consistent")
        }
        check(MixerProfile.Model.allCases.filter { MixerProfile.of($0).matches(deviceName: model.name) } == [model],
              "\(model.name) is recognised as itself only")
    }

    // Four feeds with REC OUT on CH2's: levels must land on the right channels.
    let bank = MeterBank(sampleRate: 44100, layout: .djm900nxs(recordChannel: 1))
    var samples = [Float](repeating: 0, count: 441 * 8)
    for i in 0..<441 { for c in 0..<8 { samples[i * 8 + c] = [0.5, 0.8, 0.25, 0.125][c / 2] } }
    for _ in 0..<40 {
        samples.withUnsafeMutableBytes { b in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 8, mDataByteSize: UInt32(b.count), mData: b.baseAddress))
            var t = AudioTimeStamp(), out = AudioBufferList()
            for c in bank.captures { _ = rt_ioproc(0, &t, &list, &t, &out, &t, UnsafeMutableRawPointer(c)) }
        }
    }
    settle(bank)
    let s = bank.snapshot()
    check(s.channels.map(\.maxPeak) == [0.5, nil, 0.25, 0.125] && s.master.map(\.peak).max() == 0.8,
          "REC OUT is the master and its channel stays empty")
    bank.shutdown()
}

func midi() throws {
    check(ChannelControls.numbers(for: .xone96) == nil, "the Xone:96 isn't expected to report its controls")
    guard let numbers = ChannelControls.numbers(for: .djm900nxs) else { check(false, "the DJM's controls are known"); return }
    var c = [ChannelControls](repeating: .init(), count: 4)
    ChannelControls.apply(status: 0xB0, controller: 0x01, value: 64, numbers: numbers, to: &c)
    ChannelControls.apply(status: 0xB5, controller: 0x14, value: 127, numbers: numbers, to: &c) // another MIDI channel
    ChannelControls.apply(status: 0xB0, controller: 0x5C, value: 10, numbers: numbers, to: &c)
    ChannelControls.apply(status: 0x90, controller: 0x06, value: 99, numbers: numbers, to: &c)  // a note, not a control
    ChannelControls.apply(status: 0xB0, controller: 0x18, value: 99, numbers: numbers, to: &c)  // master level
    ChannelControls.apply(status: 0xB0, controller: 0x06, value: 200, numbers: numbers, to: &c) // not a MIDI value
    var want = [ChannelControls](repeating: .init(), count: 4)
    want[0].trim = 64; want[3].fader = 127; want[3].mid = 10
    check(c == want, "trim, EQ and fader messages land on the right channel, the rest are ignored")

    // Through CoreMIDI, from a pretend mixer.
    var client = MIDIClientRef(), source = MIDIEndpointRef()
    let name = "DJM-900nexus coretests \(getpid())"
    guard MIDIClientCreateWithBlock("coretests" as CFString, &client, nil) == noErr,
          MIDISourceCreateWithProtocol(client, name as CFString, ._1_0, &source) == noErr else {
        print("  skip  CoreMIDI unavailable"); return
    }
    defer { MIDIClientDispose(client) }
    usleep(300_000)
    guard let monitor = MIDIMonitor(numbers: numbers, sourceNamed: { $0.contains(name) }) else { check(false, "MIDI monitor starts"); return }
    usleep(300_000)
    var list = MIDIEventList()
    let first = MIDIEventListInit(&list, ._1_0)
    var words: [UInt32] = [0x20B0_0100 | 100, 0x20B0_1100 | 5]
    _ = MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, first, 0, words.count, &words)
    MIDIReceivedEventList(source, &list)
    for _ in 0..<50 where monitor.controls[0].fader == nil { usleep(20_000) }
    check(monitor.controls[0].trim == 100 && monitor.controls[0].fader == 5, "positions arrive through CoreMIDI")
    MIDIEndpointDispose(source)
    for _ in 0..<50 where monitor.controls[0].trim != nil { usleep(100_000); RunLoop.current.run(until: Date()); monitor.poll() }
    check(monitor.controls[0] == ChannelControls(), "and are forgotten when the mixer goes")
    monitor.close(); monitor.close()
}

/// Not a test: run it with a new mixer plugged in to see what macOS gets from it.
func devices() throws {
    for d in AudioDevice.all() where d.inputChannels > 0 {
        let t = withUnsafeBytes(of: d.transport.bigEndian) { String(decoding: $0, as: UTF8.self) }
        print("  audio  \"\(d.name)\": \(d.inputChannels) inputs, \(d.sampleRate) Hz, \(d.bitDepth)-bit (\(d.bestBitDepth) available), transport \(t)")
    }
    for i in 0..<MIDIGetNumberOfSources() {
        var n: Unmanaged<CFString>?
        MIDIObjectGetStringProperty(MIDIGetSource(i), kMIDIPropertyDisplayName, &n)
        print("  midi   \"\((n?.takeRetainedValue() as String?) ?? "")\"")
    }
    for model in MixerProfile.Model.allCases {
        guard let d = AudioDevice.find(.of(model)) else { print("  \(model.name): not found"); continue }
        print("  \(model.name): found. Play something on one player at a time and note which feed moves.")
        for first in stride(from: 0, to: d.inputChannels - 1, by: 2) {
            let input = try LiveInput(device: d, left: UInt32(first), right: UInt32(first + 1), layout: .of(model))
            usleep(100_000); _ = input.session.takePeaks()
            sleep(2)
            let p = input.session.takePeaks()
            print(String(format: "    USB %d/%d: %.1f / %.1f dBFS", first + 1, first + 2, Level.db(p.left), Level.db(p.right)))
            input.close()
        }
    }
}

func tracklist() throws {
    let a = TrackID(sourcePlayer: 1, slot: 3, type: 1, id: 10), b = TrackID(sourcePlayer: 1, slot: 3, type: 1, id: 11)
    var list = Tracklist()
    var t = 0.0
    func run(_ seconds: Int, _ playing: [Int: TrackID]) {
        for _ in 0..<seconds { list.update(at: t, playing: playing); t += 1 }
    }
    run(59, [1: a])
    check(list.entries.isEmpty, "not listed before a minute of playing")
    run(3, [1: a])
    check(list.entries == [.init(start: 0, player: 1, track: a)], "then listed, timed from when it started")
    list.name([a: TrackInfo(title: "First")]); list.name([a: TrackInfo(title: "Another stick")])
    check(list.entries[0].info?.title == "First", "a name once written is never replaced")
    run(40, [1: a, 2: b]); run(20, [1: a]) // a 40 s headphone preview
    check(list.entries.count == 1, "a short preview isn't listed")
    let mixedIn = t
    run(30, [1: a, 2: b]); run(3, [1: a]); run(40, [1: a, 2: b])
    check(list.entries.count == 2 && list.entries[1].start == mixedIn && list.entries[1].track == b, "a short pause doesn't restart the clock")
    run(10, [:]); run(70, [2: b])
    check(list.entries.count == 2, "carrying on with the same track doesn't list it twice")
    run(10, [:]); run(70, [2: a])
    check(list.entries.count == 3, "a new track on that player is listed")

    let info = TrackInfo(title: "Title", artist: "Artist", key: "Am", bpm: 145)
    check(Tracklist.line(.init(start: 3725, player: 1, track: a, info: info)) == "1:02:05  Artist - Title  [145 BPM, Am]", "a line reads well")
    check(Tracklist.line(.init(start: 5, player: 3, track: a)) == "00:05  Unknown track (player 3)", "and says so when nothing is known")
    check(Tracklist.line(.init(start: 5, player: 3, track: a), stamp: { _ in "21:30" }) == "21:30  Unknown track (player 3)",
          "lines can carry the time of day instead")
    check(DJLink.clean("a\nb\u{0}c\u{2028}d ") == "abcd", "names can't break the file apart")

    let wav = tmp.appendingPathComponent("x Set.wav")
    let first = Tracklist.url(for: wav)
    try "keep".write(to: first, atomically: true, encoding: .utf8)
    check(first.lastPathComponent == "x Set tracklist.txt" && Tracklist.url(for: wav) != first, "an existing list is never replaced")
}

func cliplog() throws {
    let a = TrackID(sourcePlayer: 1, slot: 3, type: 1, id: 10), b = TrackID(sourcePlayer: 1, slot: 3, type: 1, id: 11)
    let start = Date(timeIntervalSinceReferenceDate: 1000)
    func clip(_ after: Double, low: Float = 1, high: Float = 0.2) -> MeterBank.Clip {
        .init(date: start.addingTimeInterval(after), low: low, mid: 0.3, high: high)
    }
    let info = TrackInfo(title: "Title", artist: "Artist", beats: (0..<600).map { UInt32($0) * 400 })
    var log = ClipLog()
    log.add(clip(0), playing: [1: a], beats: [1: 481], loaded: [:], recording: "Set", recordingTime: 2470)
    log.add(clip(1.5, high: 1), playing: [1: a, 2: b], beats: [1: 485, 2: 1], loaded: [:], recording: "Set", recordingTime: 2471.5)
    check(log.moments.count == 1 && log.moments[0].decks.count == 2 && abs(log.moments[0].duration - 1.6) < 0.001,
          "clips close together are one moment")
    check(log.moments[0].decks[0].beat == 481 && log.moments[0].decks[0].position == nil, "it keeps the first beat, awaiting the grid")
    log.name([a: info])
    check(log.moments[0].decks[0].position == 192, "the grid turns the beat into a time in the track")
    let lines = ClipLog.lines(log.moments[0])
    check(lines[0].contains("41:10 into the recording: clipped for 1.6 s, mostly low"), "says when, how long and which band")
    check(lines[1] == "    Player 1: Artist - Title, at 03:12 in the track" && lines[2] == "    Player 2: unknown track, position unknown",
          "and what was playing, and where")
    log.add(clip(10), playing: [:], beats: [:], loaded: [:], recording: nil, recordingTime: nil)
    check(log.moments.count == 2 && ClipLog.lines(log.moments[1])[1] == "    No player information"
          && !ClipLog.lines(log.moments[1])[0].contains("recording"), "a later one is separate, recorded or not")
}

/// A pretend player on this Mac: announces itself, reports a playing track, serves its database.
func djlink() throws {
    var ports = DJLinkMonitor.Ports()
    let base = UInt16(30000 + getpid() % 20000)
    ports.announce = base; ports.status = base + 1; ports.database = base + 2
    let dbPort = base + 3

    func sock(_ type: Int32, _ port: UInt16) -> Int32 {
        let fd = socket(AF_INET, type, 0)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
        var a = address(port)
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, 16) } }
        if type == SOCK_STREAM { listen(fd, 4) }
        return fd
    }
    func address(_ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = 16; a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian
        a.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        return a
    }
    func take(_ fd: Int32, _ n: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: n), done = 0
        while done < n {
            let got = out.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + done, n - done, 0) }
            if got <= 0 { throw RecorderError("closed") }
            done += got
        }
        return out
    }
    func give(_ fd: Int32, _ d: [UInt8]) { _ = d.withUnsafeBytes { send(fd, $0.baseAddress, d.count, 0) } }

    // A reply with numbers and strings, as a player sends them.
    func reply(_ kind: UInt32, _ args: [Any]) -> [UInt8] {
        func num(_ v: UInt32) -> [UInt8] { [0x11] + withUnsafeBytes(of: v.bigEndian) { Array($0) } }
        var tags = [UInt8](repeating: 0, count: 12), body: [UInt8] = []
        for (i, a) in args.enumerated() {
            if let s = a as? String {
                tags[i] = 2
                let units = Array(s.utf16) + [0]
                body += [0x26] + withUnsafeBytes(of: UInt32(units.count).bigEndian) { Array($0) }
                body += units.flatMap { [UInt8($0 >> 8), UInt8($0 & 255)] }
            } else { tags[i] = 6; body += num(UInt32(a as! Int)) }
        }
        return num(0x872349ae) + num(1) + [0x10, UInt8(kind >> 8), UInt8(kind & 255), 0x0f, UInt8(args.count), 0x14, 0, 0, 0, 12] + tags + body
    }
    func item(_ type: Int, _ value: Int, _ text: String) -> [UInt8] {
        reply(0x4101, [0, value, 0, text, 0, "", type, 0, 0, 0, 0, 0])
    }

    func gridReply(_ data: [UInt8]) -> [UInt8] {
        var out = reply(0x4602, [0x2204, 0, data.count])
        out[14] = 4 // argument count: the blob follows
        out[23] = 3 // its tag
        return out + [0x14] + withUnsafeBytes(of: UInt32(data.count).bigEndian) { Array($0) } + data
    }

    let refusing = DispatchSemaphore(value: 1) // held while the database refuses everyone
    let query = sock(SOCK_STREAM, ports.database), db = sock(SOCK_STREAM, dbPort)
    Thread.detachNewThread {
        while true {
            let c = accept(query, nil, nil)
            if c < 0 { return }
            guard refusing.wait(timeout: .now()) == .success else { close(c); continue }
            refusing.signal()
            _ = try? take(c, 19); give(c, [UInt8(dbPort >> 8), UInt8(dbPort & 255)]); close(c)
        }
    }
    Thread.detachNewThread {
        while true {
            let c = accept(db, nil, nil)
            if c < 0 { return }
            do {
                _ = try take(c, 5); give(c, [0x11, 0, 0, 0, 1])
                func request() throws { _ = try DBServer.read { try take(c, $0) } }
                try request(); give(c, reply(0x4000, [0, 4]))
                try request(); give(c, reply(0x4000, [0x2002, 4]))
                try request()
                give(c, reply(0x4001, [1, 0]) + item(0x04, 10, "Tîtle\nTwo") + item(0x07, 1, "Artist")
                        + item(0x0d, 14550, "") + item(0x0f, 2, "Am") + reply(0x4201, []))
                try request()
                var grid = [UInt8](repeating: 0, count: 20)
                for beat in 0..<1500 { // bigger than any title field may be
                    let ms = UInt32(beat) * 400
                    grid += [1, 0, 0, 0] + withUnsafeBytes(of: ms.littleEndian) { Array($0) } + [UInt8](repeating: 0, count: 8)
                }
                give(c, gridReply(grid))
            } catch {}
            close(c)
        }
    }
    defer { close(query); close(db) }

    let monitor = DJLinkMonitor.loopback(ports: ports)
    defer { monitor.shutdown() }
    let out = socket(AF_INET, SOCK_DGRAM, 0)
    defer { close(out) }
    func post(_ d: [UInt8], _ port: UInt16) {
        var a = address(port)
        _ = withUnsafePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(out, d, d.count, 0, $0, 16) }
        }
    }
    var alive = DJLink.keepAlive(player: 1, mac: [2, 0, 0, 0, 0, 2], ip: [127, 0, 0, 1])
    alive.replaceSubrange(0x0c..<0x17, with: Array("XDJ-700\0\0\0\0".utf8))
    var status = [UInt8](repeating: 0, count: 284)
    status.replaceSubrange(0..<11, with: Array("Qspt1WmJOL".utf8) + [0x0a])
    status[0x21] = 1; status[0x28] = 1; status[0x29] = 3; status[0x2a] = 1; status[0x2f] = 10; status[0x7b] = 3; status[0xa3] = 9
    func pump(_ seconds: Double, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end && !done() { post(alive, ports.announce); post(status, ports.status); usleep(100_000) }
    }

    usleep(300_000)
    pump(1)
    var s = monitor.snapshot()
    check(s.players == [1] && s.joinedAs == nil && s.playing.isEmpty, "until recording it only listens")
    monitor.setJoined(true)
    // A player that is there but says nothing, as when our packets don't reach it.
    func announceOnly(_ seconds: Double, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end && !done() { post(alive, ports.announce); usleep(100_000) }
    }
    announceOnly(5)
    check(monitor.snapshot().joinedAs == 4 && monitor.snapshot().problem == nil, "a silent player gets time to answer")
    announceOnly(10) { monitor.snapshot().problem != nil }
    check(monitor.snapshot().problem == .noAnswer, "then it says no track information is arriving")
    pump(8) { !monitor.snapshot().tracks.isEmpty }
    check(monitor.snapshot().problem == nil, "and stops saying so once the player answers")
    s = monitor.snapshot()
    let track = TrackID(sourcePlayer: 1, slot: 3, type: 1, id: 10)
    check(s.joinedAs == 4 && s.playing == [1: track] && s.beats == [1: 9], "joins as player 4 and sees what's playing, and the beat")
    check(s.tracks[track] == TrackInfo(title: "TîtleTwo", artist: "Artist", key: "Am", bpm: 145.5, beats: (0..<1500).map { UInt32($0) * 400 }),
          "fetches title, artist, key, tempo and the beat grid")

    // Another track, from a source that refuses every request, as when macOS blocks them.
    let good = status
    status[0x2f] = 11; refusing.wait()
    pump(20) { monitor.snapshot().problem != nil }
    check(monitor.snapshot().problem == .noNames, "names that never arrive are reported")
    refusing.signal()
    pump(8) { monitor.snapshot().problem == nil }
    check(monitor.snapshot().problem == nil && monitor.snapshot().tracks.count == 1, "until they do")
    status = good

    // Junk on the network must be ignored, not crash anything.
    var random = SystemRandomNumberGenerator()
    for _ in 0..<500 {
        var junk = (0..<Int.random(in: 0...600, using: &random)).map { _ in UInt8.random(in: 0...255, using: &random) }
        post(junk, ports.announce); post(junk, ports.status)
        if junk.count > 11 { junk.replaceSubrange(0..<11, with: Array("Qspt1WmJOL".utf8) + [0x0a]) }
        post(junk, ports.status)
        _ = DJLink.status(junk); _ = DJLink.announcement(junk)
        var at = 0
        _ = try? DBServer.read { n in
            guard at + n <= junk.count else { throw RecorderError("end") }
            defer { at += n }
            return Array(junk[at..<at + n])
        }
    }
    check(monitor.snapshot().players.contains(1), "junk packets are ignored")
    monitor.setJoined(false)
    usleep(500_000)
    check(monitor.snapshot().joinedAs == nil, "leaves when recording stops")
    monitor.setListening(false)
    usleep(500_000)
    let other = sock(SOCK_DGRAM, ports.announce)
    var exclusive = address(ports.announce), length = socklen_t(16)
    _ = withUnsafeMutablePointer(to: &exclusive) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(other, $0, &length) } }
    check(exclusive.sin_port == ports.announce.bigEndian && monitor.snapshot().players.isEmpty, "switched off, it frees the port")
    close(other)
    monitor.shutdown(); monitor.shutdown()
}

/// Not a test: what the real players say right now. Joins for a few seconds.
func link() throws {
    let monitor = DJLinkMonitor()
    defer { monitor.shutdown() }
    monitor.setJoined(true)
    sleep(9)
    let s = monitor.snapshot()
    print("  players \(s.players), joined as \(s.joinedAs.map(String.init) ?? "-"), problem \(String(describing: s.problem))")
    print("  playing \(s.playing.keys.sorted())")
    for (player, beat) in s.beats { if let id = s.playing[player], let b = s.tracks[id]?.beats, b.indices.contains(beat - 1) { print("  player \(player) is \(Tracklist.clock(Double(b[beat - 1]) / 1000)) into its track") } }
    for (id, t) in s.tracks { print("  id \(id.id): \(t.beats.count) beats, last at \(Tracklist.clock(Double(t.beats.last ?? 0) / 1000))")
        print("  loaded: \(t.artist) - \(t.title)  [\(t.bpm ?? 0) BPM, \(t.key)]  id \(id.id)") }
}

let groups: [String: () throws -> Void] = [
    "tracklist": tracklist, "cliplog": cliplog, "djlink": djlink, "link": link,
    "profiles": profiles, "midi": midi, "devices": devices,
    "loudness": loudness, "compare": compare, "difference": difference, "live": live, "bands": bands, "meterbank": meterbank, "meterspeed": meterspeed,
    "health": health, "slowstop": slowstop, "failedstart": failedstart, "lifecycle": lifecycle,
    "exact": exact, "long": long, "large": large, "disk": disk, "gaps": gaps,
    "crash": crash, "unplug": unplug, "blackhole": blackhole, "xone": xone,
]
let args = CommandLine.arguments
if args.count == 3, args[1] == "crash-child" { try crashChild(args[2]) }
guard args.count == 2, let run = groups[args[1]] else {
    print("usage: coretests \(groups.keys.sorted().joined(separator: "|"))"); exit(2)
}
defer { try? FileManager.default.removeItem(at: tmp) }
print("\(args[1]):")
alarm(60) // a hang is a failure
try run()
