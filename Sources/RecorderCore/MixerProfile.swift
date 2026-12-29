import Foundation

public struct StereoPair: Equatable {
    /// Zero-based USB input channels.
    public let left, right: UInt32
    public init(_ left: UInt32, _ right: UInt32) { (self.left, self.right) = (left, right) }
    public var label: String { "USB \(left + 1)/\(right + 1)" }
}

/// What differs from one supported mixer to the next.
public struct MixerProfile: Equatable, Identifiable {
    public enum Model: String, CaseIterable, Identifiable {
        case xone96, djm900nxs
        public var id: String { rawValue }
        public var name: String { self == .xone96 ? "Xone:96" : "DJM-900 nexus" }
        /// Experimental mixers have never been tried on real hardware.
        public var isExperimental: Bool { self == .djm900nxs }
        public var menuName: String { isExperimental ? "\(name) (exp)" : name }
    }

    public let model: Model
    /// What gets recorded.
    public let master: StereoPair
    /// Mixer channels 1-4. Nil where the mixer can't send that channel.
    public let channels: [StereoPair?]

    public var id: Model { model }
    public var name: String { model.name }
    public var isExperimental: Bool { model.isExperimental }
    /// The mixer reports trim, EQ and fader positions over MIDI.
    public var reportsControls: Bool { model == .djm900nxs }
    /// How many USB inputs the device must have.
    public var inputsNeeded: Int {
        let last: UInt32 = channels.compactMap { $0?.right }.reduce(master.right) { max($0, $1) }
        return Int(last) + 1
    }

    public static let xone96 = MixerProfile(
        model: .xone96, master: StereoPair(10, 11),
        channels: [StereoPair(0, 1), StereoPair(2, 3), StereoPair(4, 5), StereoPair(6, 7)])

    /// The nexus sends four stereo feeds, feed n being tied to channel n, so recording
    /// the mix (REC OUT) costs one channel's meter. `recordChannel` is 0...3.
    public static func djm900nxs(recordChannel: Int) -> MixerProfile {
        let taken = min(3, max(0, recordChannel))
        var feeds: [StereoPair] = []
        for n: UInt32 in 0..<4 { feeds.append(StereoPair(n * 2, n * 2 + 1)) }
        var channels: [StereoPair?] = feeds
        channels[taken] = nil
        return MixerProfile(model: .djm900nxs, master: feeds[taken], channels: channels)
    }

    public static func of(_ model: Model, recordChannel: Int = 3) -> MixerProfile {
        model == .xone96 ? .xone96 : .djm900nxs(recordChannel: recordChannel)
    }

    /// Whether an audio device's name is this mixer's.
    public func matches(deviceName: String) -> Bool {
        let n = deviceName.uppercased()
        switch model {
        case .xone96: return n.contains("XONE") && n.contains("96")
        case .djm900nxs:
            // The nexus 2 is a different mixer.
            return n.contains("DJM") && n.contains("900") && (n.contains("NEXUS") || n.contains("NXS"))
                && !["NXS2", "NEXUS2", "NEXUS 2", "NXS 2"].contains { n.contains($0) }
        }
    }
}
