import Foundation

/// The parts of Pioneer's PRO DJ LINK protocol needed to read what is loaded. It is
/// undocumented by Pioneer; layouts are from the Deep Symmetry analysis. Everything
/// parsed here comes off the network, so nothing is trusted.
public enum DJLink {
    static let magic: [UInt8] = Array("Qspt1WmJOL".utf8)

    public struct Announcement: Equatable {
        public let player: UInt8
        public let name: String
    }

    public struct Status: Equatable {
        public let player: UInt8
        /// Nil when nothing is loaded.
        public let track: TrackID?
        public let playing: Bool
        /// Beat of the track under the playhead, if the player knows it.
        public let beat: Int?
    }

    /// A keep-alive, as broadcast on port 50000.
    public static func announcement(_ d: [UInt8]) -> Announcement? {
        guard d.count == 54, Array(d[0..<10]) == magic, d[10] == 0x06 else { return nil }
        return Announcement(player: d[0x24], name: clean(String(decoding: d[0x0c..<0x20].prefix { $0 != 0 }, as: UTF8.self)))
    }

    /// A player status packet, as sent to us on port 50002.
    public static func status(_ d: [UInt8]) -> Status? {
        guard d.count >= 0xd0, Array(d[0..<10]) == magic, d[10] == 0x0a else { return nil }
        let id = d[0x2c..<0x30].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let track = d[0x28] == 0 || id == 0 ? nil : TrackID(sourcePlayer: d[0x28], slot: d[0x29], type: d[0x2a], id: id)
        // 3 is playing, 4 looping. Cue-button previews (7) deliberately don't count.
        let beat = d[0xa0..<0xa4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return Status(player: d[0x21], track: track, playing: d[0x7b] == 3 || d[0x7b] == 4,
                      beat: beat == 0 || beat == .max ? nil : Int(beat))
    }

    /// Announces us as `player`, laid out like a real player's keep-alive.
    public static func keepAlive(player: UInt8, mac: [UInt8], ip: [UInt8]) -> [UInt8] {
        var d = [UInt8](repeating: 0, count: 54)
        d.replaceSubrange(0..<10, with: magic)
        d[0x0a] = 0x06
        let name = Array("SetRecorder".utf8)
        d.replaceSubrange(0x0c..<0x0c + name.count, with: name)
        d[0x20] = 0x01; d[0x21] = 0x02; d[0x23] = 0x36; d[0x24] = player; d[0x25] = 0x01
        d.replaceSubrange(0x26..<0x2c, with: mac.prefix(6))
        d.replaceSubrange(0x2c..<0x30, with: ip.prefix(4))
        d[0x30] = 0x01; d[0x34] = 0x01
        return d
    }

    /// Text from a USB stick goes into a file and onto the screen: one line, no control characters.
    public static func clean(_ s: String) -> String {
        let kept = s.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }
        return String(String(String.UnicodeScalarView(kept)).prefix(200)).trimmingCharacters(in: .whitespaces)
    }
}

/// The message format of a player's track database ("dbserver").
public enum DBServer {
    public struct ProtocolError: Error {}
    /// Returns exactly n bytes or throws.
    public typealias Reader = (Int) throws -> [UInt8]

    public enum Field: Equatable {
        case number(UInt32), blob([UInt8]), string(String)
        public var number: UInt32 { if case .number(let n) = self { n } else { 0 } }
        public var string: String { if case .string(let s) = self { s } else { "" } }
    }

    static func number(_ v: UInt32, size: Int = 4) -> [UInt8] {
        [size == 1 ? 0x0f : size == 2 ? 0x10 : 0x11] + (0..<size).map { UInt8(truncatingIfNeeded: v >> (8 * (size - 1 - $0))) }
    }

    /// A message whose arguments are all numbers, which is all we ever send.
    public static func message(transaction: UInt32, kind: UInt32, arguments: [UInt32]) -> [UInt8] {
        var tags = [UInt8](repeating: 0, count: 12)
        for i in arguments.indices { tags[i] = 6 }
        var out = number(0x872349ae) + number(transaction) + number(kind, size: 2) + number(UInt32(arguments.count), size: 1)
        out += [0x14, 0, 0, 0, 12] + tags
        for a in arguments { out += number(a) }
        return out
    }

    static func field(_ read: Reader) throws -> Field {
        func big(_ n: Int) throws -> UInt32 { try read(n).reduce(0) { $0 << 8 | UInt32($1) } }
        let type = try read(1)[0]
        switch type {
        case 0x0f: return .number(try big(1))
        case 0x10: return .number(try big(2))
        case 0x11: return .number(try big(4))
        case 0x14, 0x26:
            let n = Int(try big(4))
            // Far more than any title, or the beat grid of an hours-long track, needs.
            guard n <= (type == 0x14 ? 1 << 19 : 4096) else { throw ProtocolError() }
            if type == 0x14 { return .blob(n == 0 ? [] : try read(n)) }
            let bytes = n == 0 ? [] : try read(n * 2)
            let units = stride(from: 0, to: bytes.count, by: 2).map { UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]) }
            return .string(String(decoding: units.prefix { $0 != 0 }, as: UTF16.self))
        default: throw ProtocolError()
        }
    }

    public static func read(_ reader: Reader) throws -> (kind: UInt32, arguments: [Field]) {
        guard try field(reader) == .number(0x872349ae) else { throw ProtocolError() }
        _ = try field(reader) // transaction
        let kind = try field(reader).number
        let count = Int(try field(reader).number)
        guard count <= 12, case .blob(let tags) = try field(reader), tags.count == 12 else { throw ProtocolError() }
        var arguments: [Field] = []
        for i in 0..<count {
            // An empty blob is announced by a length of zero and then not sent at all.
            if tags[i] == 3, arguments.last == .number(0) { arguments.append(.blob([])); continue }
            arguments.append(try field(reader))
        }
        return (kind, arguments)
    }

    /// Asks an open database connection about one track, speaking as player `asking`.
    public static func metadata(for track: TrackID, asking: UInt8, send: ([UInt8]) throws -> Void, receive: Reader) throws -> TrackInfo {
        try send(number(1))
        _ = try receive(5)
        try send(message(transaction: 0xffff_fffe, kind: 0x0000, arguments: [UInt32(asking)]))
        _ = try read(receive)
        let target = UInt32(asking) << 24 | 1 << 16 | UInt32(track.slot) << 8 | UInt32(track.type)
        // Type 1 is a rekordbox track; unanalysed files and CDs use a different request.
        try send(message(transaction: 1, kind: track.type == 1 ? 0x2002 : 0x2202, arguments: [target, track.id]))
        let found = try read(receive)
        guard found.kind == 0x4000, found.arguments.count >= 2 else { throw ProtocolError() }
        let count = found.arguments[1].number
        guard count > 0, count <= 64 else { throw ProtocolError() }
        try send(message(transaction: 2, kind: 0x3000, arguments: [target, 0, count, 0, count, 0]))
        var info = TrackInfo()
        for _ in 0..<(count + 2) { // header, items, footer
            let m = try read(receive)
            if m.kind == 0x4201 { break }
            guard m.kind == 0x4101, m.arguments.count >= 7 else { continue }
            let value = m.arguments[1].number, text = DJLink.clean(m.arguments[3].string)
            switch m.arguments[6].number & 0xff {
            case 0x04: info.title = text
            case 0x07: info.artist = text
            case 0x0f: info.key = text
            case 0x0d: info.bpm = value > 0 ? Double(value) / 100 : nil
            default: break
            }
        }
        // Only analysed tracks have a grid, and the names are worth keeping without it.
        if track.type == 1 {
            info.beats = (try? beatGrid(for: track, asking: asking, send: send, receive: receive)) ?? []
        }
        return info
    }

    private static func beatGrid(for track: TrackID, asking: UInt8, send: ([UInt8]) throws -> Void, receive: Reader) throws -> [UInt32] {
        let target = UInt32(asking) << 24 | 8 << 16 | UInt32(track.slot) << 8 | UInt32(track.type)
        try send(message(transaction: 3, kind: 0x2204, arguments: [target, track.id]))
        let m = try read(receive)
        guard m.kind == 0x4602, m.arguments.count >= 4, case .blob(let data) = m.arguments[3] else { return [] }
        // A 20-byte header, then 16 bytes a beat with the time at offset 4, little-endian.
        return stride(from: 20, to: data.count - 15, by: 16).map { at in
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[at + 4 + $1]) << (8 * $1) }
        }
    }
}
