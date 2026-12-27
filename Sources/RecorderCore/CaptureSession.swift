import CRealtime
import Foundation

public struct RecordingResult {
    public let frames: UInt64
    /// Frames lost for any reason while recording. Zero means a perfect take.
    public let lostFrames: UInt64
    public let clippedSamples: UInt64
    public let error: Error?
}

/// Drains the real-time buffer on its own thread: discards audio while idle, writes it while recording.
public final class CaptureSession {
    public let capture: OpaquePointer
    private let lock = NSLock() // guards everything below, and reading from the ring
    private var writer: WAVWriter?
    private var baseline = RTStats()
    private var failure: Error?
    private var running = true
    private let chunk = 8192
    private let scratch: UnsafeMutablePointer<Float>
    private let finished = DispatchSemaphore(value: 0)

    // Separate, so the UI never waits for the disk.
    private let statusLock = NSLock()
    private var _frames: UInt64 = 0
    private var _failed = false
    private var waiting = 0 // callers queued for `lock`

    /// `isValid` is polled about every 20 ms; once it returns false no more audio is accepted.
    public init(left: UInt32, right: UInt32, capacityFrames: UInt32 = 1 << 21, isValid: (() -> Bool)? = nil) {
        capture = rt_create(capacityFrames, left, right)!
        scratch = .allocate(capacity: chunk * 2)
        let t = Thread { [self] in
            var alive = true
            while alive {
                // A thread of our own has no run loop to empty the pool for it.
                autoreleasepool {
                    if let isValid, !isValid() { rt_halt(capture) }
                    lock.lock()
                    alive = running
                    let n = drainOnce(upTo: chunk)
                    lock.unlock()
                    if !alive { return }
                    // NSLock isn't fair: while behind, step aside or Stop could wait forever.
                    if n == 0 { usleep(20_000) } else if hasWaiters { usleep(1_000) }
                }
            }
            finished.signal()
        }
        t.qualityOfService = .userInitiated
        t.start()
    }

    /// The audio device must be stopped before calling this. Safe to call more than once.
    public func shutdown() {
        let wasRunning = withRing { () -> Bool in
            defer { running = false }
            return running
        }
        if wasRunning { finished.wait() }
    }

    // Freed here rather than in shutdown(), so a late call can't touch freed memory.
    deinit {
        rt_destroy(capture)
        scratch.deallocate()
    }

    public var framesWritten: UInt64 { statusLock.lock(); defer { statusLock.unlock() }; return _frames }
    public var writeFailed: Bool { statusLock.lock(); defer { statusLock.unlock() }; return _failed }
    public var stats: RTStats { rt_stats(capture) }
    public var isHalted: Bool { rt_is_halted(capture) }

    public func takePeaks() -> (left: Float, right: Float) {
        var l: Float = 0, r: Float = 0
        rt_take_peaks(capture, &l, &r)
        return (l, r)
    }

    public func startRecording(to newWriter: WAVWriter) {
        withRing {
            precondition(writer == nil)
            drain(to: rt_stats(capture).framesCaptured) // discards what was heard before Record
            failure = nil
            baseline = rt_stats(capture)
            writer = newWriter
            setStatus(frames: 0, failed: false)
        }
    }

    /// Writes everything captured so far, then finalises the file.
    public func stopRecording() -> RecordingResult? {
        withRing {
            guard let w = writer else { return nil }
            let end = rt_stats(capture)
            // Only up to `end`: the device is still running and may outpace the disk.
            drain(to: end.framesCaptured)
            do { try w.finish() } catch { failure = failure ?? error }
            writer = nil
            return RecordingResult(
                frames: w.frames,
                lostFrames: (end.framesDropped - baseline.framesDropped) + (end.framesMissing - baseline.framesMissing),
                clippedSamples: end.clippedSamples - baseline.clippedSamples,
                error: failure)
        }
    }

    private func drain(to end: UInt64) {
        var read = rt_stats(capture).framesRead
        while read < end {
            let n = drainOnce(upTo: Int(min(UInt64(chunk), end - read)))
            if n == 0 { break }
            read += UInt64(n)
        }
    }

    private func drainOnce(upTo limit: Int) -> UInt32 {
        let n = rt_read(capture, scratch, UInt32(limit))
        if n > 0, let w = writer, failure == nil {
            do { try w.append(UnsafeBufferPointer(start: scratch, count: Int(n) * 2)) }
            catch { failure = error }
            setStatus(frames: w.frames, failed: failure != nil)
        }
        return n
    }

    private func withRing<T>(_ body: () -> T) -> T {
        statusLock.lock(); waiting += 1; statusLock.unlock()
        lock.lock(); defer { lock.unlock() }
        statusLock.lock(); waiting -= 1; statusLock.unlock()
        return body()
    }

    private var hasWaiters: Bool { statusLock.lock(); defer { statusLock.unlock() }; return waiting > 0 }

    private func setStatus(frames: UInt64, failed: Bool) {
        statusLock.lock(); _frames = frames; _failed = failed; statusLock.unlock()
    }
}
