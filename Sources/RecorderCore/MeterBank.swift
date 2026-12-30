import CRealtime
import Foundation

/// Meters for channels 1-4 and the master. Has its own buffers, fed by its own audio
/// callbacks, so nothing here can touch the recording.
public final class MeterBank {
    public static let historyBlocks = 300 // 30 s
    static let headroomBlocks = 100       // 10 s

    public struct Clip: Equatable {
        public let date: Date
        public let low, mid, high: Float
        public init(date: Date, low: Float, mid: Float, high: Float) {
            (self.date, self.low, self.mid, self.high) = (date, low, mid, high)
        }
    }

    public struct Snapshot: Equatable {
        public var channels = [ChannelMeter.Reading](repeating: .init(), count: 4)
        /// Newest last.
        public var master: [BandMeter.Block] = []
        /// The master's maxima since the last `resetMix`.
        public var mix = ChannelMeter.Reading()
        public init() {}

        /// dB left before the recording clips, judged over the last 10 seconds.
        public var headroom: Float? {
            let peak = master.suffix(MeterBank.headroomBlocks).map(\.peak).max() ?? 0
            return peak < Level.silence ? nil : max(0, -Level.db(peak))
        }
    }

    /// Client data for rt_ioproc, one per metered pair.
    public let captures: [OpaquePointer]
    private let targets: [Int] // the channel each capture feeds; 4 is the master

    private let lock = NSLock() // guards the meters, `state` and `running`
    private var channels: [ChannelMeter]
    private var bands: BandMeter
    private var mix: ChannelMeter
    private var state = Snapshot()
    private var clips: [Clip] = [] // clipped blocks nobody has collected yet
    private var running = true
    private let chunk = 4096
    private let scratch: UnsafeMutablePointer<Float>
    private let finished = DispatchSemaphore(value: 0)

    public init(sampleRate: Double, layout: MixerProfile = .xone96, capacityFrames: UInt32 = 1 << 18) {
        let wanted = (layout.channels + [layout.master]).enumerated().compactMap { i, pair in pair.map { (i, $0) } }
        targets = wanted.map { $0.0 }
        captures = wanted.map { rt_create(capacityFrames, $0.1.left, $0.1.right)! }
        channels = (0..<4).map { _ in ChannelMeter(sampleRate: sampleRate) }
        bands = BandMeter(sampleRate: sampleRate)
        mix = ChannelMeter(sampleRate: sampleRate, resetsOnSilence: false)
        scratch = .allocate(capacity: chunk * 2)
        let t = Thread { [self] in
            var alive = true
            while alive {
                autoreleasepool {
                    var busy = false
                    for i in captures.indices {
                        let n = rt_read(captures[i], scratch, UInt32(chunk))
                        if n == 0 { continue }
                        if n == UInt32(chunk) { busy = true }
                        analyse(targets[i], UnsafeBufferPointer(start: scratch, count: Int(n) * 2))
                    }
                    lock.lock(); alive = running; lock.unlock()
                    if alive && !busy { usleep(20_000) }
                }
            }
            finished.signal()
        }
        t.qualityOfService = .utility
        t.start()
    }

    /// The audio callbacks must be stopped before calling this. Safe to call more than once.
    public func shutdown() {
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()
        if wasRunning { finished.wait() }
    }

    deinit {
        captures.forEach { rt_destroy($0) }
        scratch.deallocate()
    }

    public func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    public func reset(channel: Int) {
        lock.lock(); defer { lock.unlock() }
        guard channels.indices.contains(channel) else { return }
        channels[channel].reset()
        state.channels[channel] = channels[channel].reading
    }

    public func resetAll() {
        for i in 0..<4 { reset(channel: i) }
    }

    public func resetMix() {
        lock.lock(); defer { lock.unlock() }
        mix.reset()
        state.mix = mix.reading
    }

    /// The master blocks that clipped since the last call.
    public func takeClips() -> [Clip] {
        lock.lock(); defer { lock.unlock() }
        defer { clips = [] }
        return clips
    }

    private func analyse(_ index: Int, _ samples: UnsafeBufferPointer<Float>) {
        lock.lock(); defer { lock.unlock() }
        if index < channels.count {
            channels[index].process(samples)
            state.channels[index] = channels[index].reading
            return
        }
        mix.process(samples)
        state.mix = mix.reading
        for block in bands.process(samples) {
            state.master.append(block)
            if block.peak >= Level.clip, clips.count < 600 {
                clips.append(Clip(date: Date(), low: block.low, mid: block.mid, high: block.high))
            }
        }
        if state.master.count > MeterBank.historyBlocks {
            state.master.removeFirst(state.master.count - MeterBank.historyBlocks)
        }
    }
}
