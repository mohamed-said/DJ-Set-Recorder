import Foundation

/// Every moment the master clipped, and what the players were playing then.
public struct ClipLog {
    public struct Deck: Equatable {
        public let player: Int
        public let track: TrackID
        /// Beat of the track when it clipped, counted from 1.
        public let beat: Int?
        public var info: TrackInfo?

        /// Seconds into the track, from its beat grid.
        public var position: Double? {
            guard let beat, let beats = info?.beats, beats.indices.contains(beat - 1) else { return nil }
            return Double(beats[beat - 1]) / 1000
        }
    }

    public struct Moment: Equatable {
        public let date: Date
        public fileprivate(set) var end: Date
        /// Set if it was being recorded: the recording's name and the position in it.
        public let recording: String?
        public let recordingTime: Double?
        public fileprivate(set) var low, mid, high: Float
        /// Everything that was playing. The players can't say which of it was in the mix.
        public fileprivate(set) var decks: [Deck]

        public var duration: Double { end.timeIntervalSince(date) }
        public var strongest: String {
            low >= mid && low >= high ? "low" : mid >= high ? "mid" : "high"
        }
    }

    /// Clipping that comes back within this is the same moment.
    static let gap = 2.0
    static let limit = 2000

    public private(set) var moments: [Moment] = []

    public init() {}

    /// One clipped 100 ms block of the master.
    public mutating func add(_ clip: MeterBank.Clip, playing: [Int: TrackID], beats: [Int: Int],
                             loaded: [TrackID: TrackInfo], recording: String?, recordingTime: Double?) {
        let decks = playing.sorted { $0.key < $1.key }.map {
            Deck(player: $0.key, track: $0.value, beat: beats[$0.key], info: loaded[$0.value])
        }
        let end = clip.date.addingTimeInterval(0.1)
        if var last = moments.last, last.recording == recording, clip.date.timeIntervalSince(last.end) <= ClipLog.gap {
            last.end = max(last.end, end)
            (last.low, last.mid, last.high) = (max(last.low, clip.low), max(last.mid, clip.mid), max(last.high, clip.high))
            last.decks += decks.filter { d in !last.decks.contains { $0.player == d.player && $0.track == d.track } }
            moments[moments.count - 1] = last
        } else if moments.count < ClipLog.limit {
            moments.append(Moment(date: clip.date, end: end, recording: recording, recordingTime: recordingTime,
                                  low: clip.low, mid: clip.mid, high: clip.high, decks: decks))
        }
    }

    /// Fills in names and beat grids that arrived after the clip.
    public mutating func name(_ loaded: [TrackID: TrackInfo]) {
        for m in moments.indices {
            for d in moments[m].decks.indices where moments[m].decks[d].info == nil {
                moments[m].decks[d].info = loaded[moments[m].decks[d].track]
            }
        }
    }

    public static func lines(_ m: Moment) -> [String] {
        var head = m.date.formatted(date: .omitted, time: .standard)
        if let t = m.recordingTime { head += ", \(Tracklist.clock(t)) into the recording" }
        head += String(format: ": clipped for %.1f s, mostly ", m.duration) + m.strongest
        let decks = m.decks.map { d in
            var text = "    Player \(d.player): "
            if let info = d.info, !info.title.isEmpty {
                text += info.artist.isEmpty ? info.title : "\(info.artist) - \(info.title)"
            } else {
                text += "unknown track"
            }
            return text + (d.position.map { ", at \(Tracklist.clock($0)) in the track" } ?? ", position unknown")
        }
        return [head] + (decks.isEmpty ? ["    No player information"] : decks)
    }

    public static func text(_ moments: [Moment], title: String) -> String {
        ([title, ""] + moments.flatMap(lines)).joined(separator: "\n") + "\n"
    }
}
