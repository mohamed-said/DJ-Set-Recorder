import Foundation

public struct TrackInfo: Equatable {
    public var title = "", artist = "", key = ""
    public var bpm: Double?
    /// When each beat falls, in milliseconds from the start of the track.
    public var beats: [UInt32]
    public init(title: String = "", artist: String = "", key: String = "", bpm: Double? = nil, beats: [UInt32] = []) {
        (self.title, self.artist, self.key, self.bpm, self.beats) = (title, artist, key, bpm, beats)
    }
}

/// Which track, wherever it was loaded from.
public struct TrackID: Hashable {
    public let sourcePlayer, slot, type: UInt8
    public let id: UInt32
    public init(sourcePlayer: UInt8, slot: UInt8, type: UInt8, id: UInt32) {
        (self.sourcePlayer, self.slot, self.type, self.id) = (sourcePlayer, slot, type, id)
    }
}

/// Decides which tracks made it into the set. The players don't know where the mixer's
/// faders are, and a headphone preview looks like playing, so a track counts once it
/// has played for `minimum` seconds without stopping.
public struct Tracklist {
    public struct Entry: Equatable {
        /// Seconds into the recording at which this run of playing began.
        public let start: Double
        public let player: Int
        public let track: TrackID
        /// Kept with the entry: the same ID means another track once the USB stick is swapped.
        public var info: TrackInfo?
        public init(start: Double, player: Int, track: TrackID, info: TrackInfo? = nil) {
            (self.start, self.player, self.track, self.info) = (start, player, track, info)
        }
    }

    public static let minimum = 60.0
    /// Shorter pauses don't break a run: nudges, beat jumps, a missed packet.
    static let tolerated = 5.0

    private struct Run {
        var track: TrackID
        var start, lastPlayed: Double
        var listed = false
    }
    private var runs: [Int: Run] = [:]
    private var lastListed: [Int: TrackID] = [:]
    public private(set) var entries: [Entry] = []

    public init() {}

    /// Call about once a second. `playing` holds only the players that are playing right now.
    /// Returns true if the list grew.
    @discardableResult
    public mutating func update(at now: Double, playing: [Int: TrackID]) -> Bool {
        var grew = false
        for (player, run) in runs where now - run.lastPlayed > Tracklist.tolerated {
            runs[player] = nil
        }
        for (player, track) in playing.sorted(by: { $0.key < $1.key }) {
            if runs[player]?.track != track { runs[player] = Run(track: track, start: now, lastPlayed: now) }
            runs[player]!.lastPlayed = now
            let run = runs[player]!
            guard !run.listed, now - run.start >= Tracklist.minimum else { continue }
            runs[player]!.listed = true
            // Resuming the same track on the same player isn't a new entry.
            guard lastListed[player] != track else { continue }
            lastListed[player] = track
            entries.append(Entry(start: run.start, player: player, track: track))
            entries.sort { $0.start < $1.start }
            grew = true
        }
        return grew
    }

    /// Fills in names that have arrived. `loaded` describes what is on the players now.
    public mutating func name(_ loaded: [TrackID: TrackInfo]) {
        for i in entries.indices where entries[i].info == nil { entries[i].info = loaded[entries[i].track] }
    }

    public static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// One line of text for a track. Falls back to the player number if nothing is known.
    /// `stamp` writes the start time: a position in a recording unless told otherwise.
    public static func line(_ entry: Entry, stamp: (Double) -> String = Tracklist.clock) -> String {
        guard let info = entry.info, !info.title.isEmpty else { return "\(stamp(entry.start))  Unknown track (player \(entry.player))" }
        let name = info.artist.isEmpty ? info.title : "\(info.artist) - \(info.title)"
        let extra = [info.bpm.map { String(format: "%g BPM", $0) }, info.key.isEmpty ? nil : info.key]
            .compactMap { $0 }.joined(separator: ", ")
        return "\(stamp(entry.start))  \(name)" + (extra.isEmpty ? "" : "  [\(extra)]")
    }

    public func lines(stamp: (Double) -> String = Tracklist.clock) -> [String] {
        entries.map { Tracklist.line($0, stamp: stamp) }
    }

    public func text(title: String, footer: String? = nil, stamp: (Double) -> String = Tracklist.clock) -> String {
        ([title, ""] + lines(stamp: stamp) + (footer.map { ["", $0] } ?? [])).joined(separator: "\n") + "\n"
    }

    /// Where the notes on a recording go: beside it, without replacing anything already there.
    public static func url(for recording: URL, kind: String = "tracklist") -> URL {
        let base = recording.deletingPathExtension().path + " " + kind
        var url = URL(fileURLWithPath: base + ".txt"), n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = URL(fileURLWithPath: "\(base) \(n).txt"); n += 1
        }
        return url
    }
}
