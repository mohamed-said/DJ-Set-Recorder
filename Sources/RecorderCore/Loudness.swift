import Foundation

/// Second-order filter, transposed direct form II.
public struct Biquad {
    public let b0, b1, b2, a1, a2: Double
    private var z1 = 0.0, z2 = 0.0

    init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        (self.b0, self.b1, self.b2, self.a1, self.a2) = (b0, b1, b2, a1, a2)
    }

    @inline(__always) mutating func step(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    /// Stops decaying tails from turning into very slow denormal numbers.
    mutating func flush() {
        if abs(z1) < 1e-30 { z1 = 0 }
        if abs(z2) < 1e-30 { z2 = 0 }
    }

    /// The two K-weighting stages of ITU-R BS.1770, for any sample rate.
    public static func kWeighting(sampleRate fs: Double) -> (shelf: Biquad, highPass: Biquad) {
        var k = tan(.pi * 1681.974450955533 / fs), q = 0.7071752369554196
        let vh = pow(10, 3.999843853973347 / 20), vb = pow(vh, 0.4996667741545416)
        var a0 = 1 + k / q + k * k
        let shelf = Biquad(b0: (vh + vb * k / q + k * k) / a0, b1: 2 * (k * k - vh) / a0,
                           b2: (vh - vb * k / q + k * k) / a0,
                           a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
        k = tan(.pi * 38.13547087602444 / fs); q = 0.5003270373238773
        a0 = 1 + k / q + k * k
        let highPass = Biquad(b0: 1, b1: -2, b2: 1, a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
        return (shelf, highPass)
    }

    /// Butterworth section. Two in a row make a Linkwitz-Riley crossover.
    static func butterworth(highPass: Bool, frequency: Double, sampleRate: Double) -> Biquad {
        let k = tan(.pi * frequency / sampleRate), a0 = 1 + 2.0.squareRoot() * k + k * k
        let gain = (highPass ? 1 : k * k) / a0
        return Biquad(b0: gain, b1: (highPass ? -2 : 2) * gain, b2: gain,
                      a1: 2 * (k * k - 1) / a0, a2: (1 - 2.0.squareRoot() * k + k * k) / a0)
    }
}

public enum Level {
    /// Anything quieter than this counts as silence (-60 dBFS).
    public static let silence: Float = 0.001
    /// The same threshold the recorder uses to count clipped samples.
    public static let clip: Float = 0.9999
    public static func db(_ v: Float) -> Float { v > 0 ? 20 * log10(v) : -.infinity }
}

/// Peak and short-term loudness of one stereo input, updated every 100 ms.
public struct ChannelMeter {
    public struct Reading: Equatable {
        /// Peak of the latest 100 ms, linear.
        public var level: Float = 0
        /// Highest sample since the last reset. Nil until something is heard.
        public var maxPeak: Float?
        /// Loudest 3-second stretch since the last reset, in LUFS. Nil until 3 seconds are heard.
        public var maxLoudness: Double?
        /// Loudness of the latest 3 seconds, in LUFS, or of what there is after the first
        /// second. Nil when nothing is playing.
        public var now: Double?
        public init(level: Float = 0, maxPeak: Float? = nil, maxLoudness: Double? = nil, now: Double? = nil) {
            (self.level, self.maxPeak, self.maxLoudness, self.now) = (level, maxPeak, maxLoudness, now)
        }

        /// What channels are compared by: the maximum, or an estimate until there is one.
        public var loudness: Double? { maxLoudness ?? now }
        public var isEstimate: Bool { maxLoudness == nil && now != nil }
    }

    static let windowBlocks = 30 // 3 s
    static let enoughBlocks = 10 // 1 s of sound: enough for an estimate
    static let pauseBlocks = 10  // 1 s of silence: nothing is playing now
    /// 2 s of silence: what plays next is measured afresh. Longer than a one-bar break at
    /// 120 BPM, shorter than it takes to load a track and start it.
    static let gapBlocks = 20
    static let resetBlocks = 100 // 10 s of silence: forget what was there

    public private(set) var reading = Reading()

    private let blockSize: Int
    private var shelfL, shelfR, highL, highR: Biquad
    private var count = 0, energy = 0.0, peak: Float = 0
    private var window: [(energy: Double, heard: Bool)] = []
    private var silentBlocks = 0
    private let resetsOnSilence: Bool

    /// `resetsOnSilence` suits a channel; a meter for a whole set keeps its maximum.
    public init(sampleRate: Double, resetsOnSilence: Bool = true) {
        self.resetsOnSilence = resetsOnSilence
        blockSize = max(1, Int((sampleRate / 10).rounded()))
        let k = Biquad.kWeighting(sampleRate: sampleRate)
        (shelfL, shelfR, highL, highR) = (k.shelf, k.shelf, k.highPass, k.highPass)
    }

    public mutating func process(_ interleaved: UnsafeBufferPointer<Float>) {
        var i = 0
        while i + 1 < interleaved.count {
            var l = interleaved[i], r = interleaved[i + 1]
            if !l.isFinite { l = 0 }
            if !r.isFinite { r = 0 }
            peak = max(peak, abs(l), abs(r))
            let kl = highL.step(shelfL.step(Double(l))), kr = highR.step(shelfR.step(Double(r)))
            energy += kl * kl + kr * kr
            count += 1
            if count == blockSize { closeBlock() }
            i += 2
        }
    }

    public mutating func reset() {
        reading.maxPeak = nil
        reading.maxLoudness = nil
        reading.now = nil
        window = []
        // The unfinished block too, or the end of the old track would count towards the new one.
        (count, energy, peak) = (0, 0, 0)
    }

    private mutating func closeBlock() {
        let mean = energy / Double(count), p = peak
        count = 0; energy = 0; peak = 0
        shelfL.flush(); shelfR.flush(); highL.flush(); highR.flush()
        reading.level = p

        if p < Level.silence {
            silentBlocks += 1
            if resetsOnSilence, silentBlocks >= ChannelMeter.resetBlocks { reset(); return }
        } else {
            // Loading a track takes longer than this, and it needs no help from the players.
            // The old maximum stays up until then, so pausing alone loses nothing.
            if resetsOnSilence, silentBlocks >= ChannelMeter.gapBlocks { reset() }
            silentBlocks = 0
        }
        // Nothing is measured until the first sound, so leading silence can't count.
        guard p >= Level.silence || reading.maxPeak != nil else { return }

        reading.maxPeak = max(reading.maxPeak ?? 0, p)
        window.append((mean, p >= Level.silence))
        if window.count > ChannelMeter.windowBlocks { window.removeFirst() }
        let heard = window.filter(\.heard)
        // A tap on the cue button says nothing about the track.
        guard heard.count >= ChannelMeter.enoughBlocks, silentBlocks < ChannelMeter.pauseBlocks else {
            reading.now = nil
            return
        }
        let full = window.count == ChannelMeter.windowBlocks
        let used = full ? window : heard
        let lufs = -0.691 + 10 * log10(used.reduce(0) { $0 + $1.energy } / Double(used.count))
        guard lufs.isFinite else { return }
        reading.now = lufs
        // Only whole 3-second windows count, so an early estimate never sticks.
        if full { reading.maxLoudness = max(reading.maxLoudness ?? -.infinity, lufs) }
    }
}

/// Low, mid and high peaks of the master, one set every 100 ms.
public struct BandMeter {
    public static let lowCut = 250.0, highCut = 2500.0

    public struct Block: Equatable {
        /// Linear peaks.
        public var low: Float, mid: Float, high: Float, peak: Float
    }

    private let blockSize: Int
    private var filters: [[Biquad]] // per side: low ×2, mid high-pass ×2, mid low-pass ×2, high ×2
    private var count = 0
    private var current = Block(low: 0, mid: 0, high: 0, peak: 0)

    public init(sampleRate fs: Double) {
        blockSize = max(1, Int((fs / 10).rounded()))
        let lp1 = Biquad.butterworth(highPass: false, frequency: BandMeter.lowCut, sampleRate: fs)
        let hp1 = Biquad.butterworth(highPass: true, frequency: BandMeter.lowCut, sampleRate: fs)
        let lp2 = Biquad.butterworth(highPass: false, frequency: BandMeter.highCut, sampleRate: fs)
        let hp2 = Biquad.butterworth(highPass: true, frequency: BandMeter.highCut, sampleRate: fs)
        let side = [lp1, lp1, hp1, hp1, lp2, lp2, hp2, hp2]
        filters = [side, side]
    }

    /// Returns the blocks completed by these samples.
    public mutating func process(_ interleaved: UnsafeBufferPointer<Float>) -> [Block] {
        var done: [Block] = []
        var i = 0
        while i + 1 < interleaved.count {
            for side in 0..<2 {
                var x = interleaved[i + side]
                if !x.isFinite { x = 0 }
                current.peak = max(current.peak, abs(x))
                filters[side].withUnsafeMutableBufferPointer { f in
                    let v = Double(x)
                    current.low = max(current.low, Float(abs(f[1].step(f[0].step(v)))))
                    current.mid = max(current.mid, Float(abs(f[5].step(f[4].step(f[3].step(f[2].step(v)))))))
                    current.high = max(current.high, Float(abs(f[7].step(f[6].step(v)))))
                }
            }
            count += 1
            if count == blockSize {
                done.append(current)
                current = Block(low: 0, mid: 0, high: 0, peak: 0)
                count = 0
                for side in 0..<2 { for n in filters[side].indices { filters[side][n].flush() } }
            }
            i += 2
        }
        return done
    }
}

/// The loudest the master has been over a whole set, and when. Outlives the meters,
/// which are replaced whenever the mixer reconnects.
public struct MixPeak: Equatable {
    public private(set) var loudness: Double?
    /// Seconds into the recording, if it was recording then.
    public private(set) var loudnessAt: Double?
    public private(set) var peak: Float?

    public init() {}

    public mutating func take(_ reading: ChannelMeter.Reading, at time: Double?) {
        if let l = reading.maxLoudness, l > (loudness ?? -.infinity) { (loudness, loudnessAt) = (l, time) }
        if let p = reading.maxPeak { peak = max(peak ?? 0, p) }
    }

    public var summary: String? {
        guard let loudness, let peak else { return nil }
        let when = loudnessAt.map { " at \(Tracklist.clock($0))" } ?? ""
        let top = peak >= Level.clip ? "clipped" : String(format: "peak %.1f dB", Level.db(peak))
        return String(format: "Loudest %.1f LUFS", loudness) + when + ", " + top
    }
}

/// How one channel's track compares with the loudest of them.
public enum Comparison: Equatable {
    case noSignal
    /// Heard, but not for a second yet.
    case listening
    case loudest
    case matches(Int)
    case quieter(than: Int, db: Double)

    public static func of(_ channels: [ChannelMeter.Reading]) -> [Comparison] {
        let top = channels.indices
            .compactMap { i in channels[i].loudness.map { (index: i, lufs: $0) } }
            .max { $0.lufs < $1.lufs }
        return channels.indices.map { i in
            guard let own = channels[i].loudness, let top else {
                return channels[i].maxPeak == nil ? .noSignal : .listening
            }
            if i == top.index { return .loudest }
            let gap = top.lufs - own
            return gap < 0.5 ? .matches(top.index) : .quieter(than: top.index, db: gap)
        }
    }
}
