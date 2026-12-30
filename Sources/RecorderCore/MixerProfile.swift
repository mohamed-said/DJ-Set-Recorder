import Foundation

public struct StereoPair: Equatable {
    /// Zero-based USB input channels.
    public let left, right: UInt32
    public init(_ left: UInt32, _ right: UInt32) { (self.left, self.right) = (left, right) }
    public var label: String { "USB \(left + 1)/\(right + 1)" }
}

/// What differs from one supported mixer to the next. Everything that depends on the model is
/// a `switch` without a default, so a new mixer doesn't compile until each question is answered.
public struct MixerProfile: Equatable, Identifiable {
    public enum Model: String, CaseIterable, Identifiable {
        case xone96, djm900nxs
        public var id: String { rawValue }
        public var name: String {
            switch self {
            case .xone96: "Xone:96"
            case .djm900nxs: "DJM-900 nexus"
            }
        }
        /// Experimental mixers have never been tried on real hardware.
        public var isExperimental: Bool {
            switch self {
            case .xone96: false
            case .djm900nxs: true
            }
        }
        public var menuName: String { isExperimental ? "\(name) (exp)" : name }
    }

    public let model: Model
    /// What gets recorded.
    public let master: StereoPair
    /// Mixer channels 1-4, always four. Nil where the mixer can't send that channel.
    public let channels: [StereoPair?]
    /// The channel, 0...3, whose feed the user gave up to carry the recording. Nil on mixers
    /// that send the master separately.
    public let recordChannel: Int?

    public var id: Model { model }
    public var name: String { model.name }
    public var isExperimental: Bool { model.isExperimental }
    /// The mixer reports trim, EQ and fader positions over MIDI.
    public var reportsControls: Bool { ChannelControls.numbers(for: model) != nil }
    /// Whether macOS must list the device as plain USB. A vendor driver, as Pioneer's is, may not.
    public var needsPlainUSB: Bool {
        switch model {
        case .xone96: true
        case .djm900nxs: false
        }
    }

    // MARK: - Wording

    /// What the mixer calls the signal being recorded.
    public var masterName: String {
        switch model {
        case .xone96: "Master"
        case .djm900nxs: "REC OUT"
        }
    }
    /// Where in the mixer the channel feeds are taken from.
    public var channelSource: String {
        switch model {
        case .xone96, .djm900nxs: "before gain, EQ and fader"
        }
    }
    /// What to check when nothing is heard while recording.
    public var silenceHint: String {
        switch model {
        case .xone96: "No sound on USB 11/12. Check that the mixer's USB 11/12 switch is set to MST."
        case .djm900nxs: "No sound on \(master.label). In Pioneer's settings utility, set that feed to REC OUT."
        }
    }
    /// What has to be set up before the mixer sends the right signals, if anything.
    public var setupHint: String? {
        switch model {
        case .xone96: return nil
        case .djm900nxs:
            let others = channels.indices.filter { channels[$0] != nil }.map { "CH\($0 + 1)" }.joined(separator: ", ")
            let free = (recordChannel ?? 3) + 1
            return "In Pioneer's settings utility, under Mixer Output, set \(others) to their Timecode input (CD/LINE or DIGITAL, matching how each player is connected) and CH\(free) to REC OUT."
        }
    }
    /// How to make the mixer send its knob and fader positions, if it can.
    public var controlsHint: String? {
        switch model {
        case .xone96: nil
        case .djm900nxs: "To see trim, EQ and fader positions, turn on MIDI on the mixer, then hold its START/STOP button for a second."
        }
    }

    // MARK: - Layout

    /// How many USB inputs the device must have.
    public var inputsNeeded: Int {
        let last: UInt32 = channels.compactMap { $0?.right }.reduce(master.right) { max($0, $1) }
        return Int(last) + 1
    }

    public static let xone96 = MixerProfile(
        model: .xone96, master: StereoPair(10, 11),
        channels: [StereoPair(0, 1), StereoPair(2, 3), StereoPair(4, 5), StereoPair(6, 7)],
        recordChannel: nil)

    /// The nexus sends four stereo feeds, feed n being tied to channel n, so recording
    /// the mix (REC OUT) costs one channel's meter. `recordChannel` is 0...3.
    public static func djm900nxs(recordChannel: Int) -> MixerProfile {
        let taken = min(3, max(0, recordChannel))
        var feeds: [StereoPair] = []
        for n: UInt32 in 0..<4 { feeds.append(StereoPair(n * 2, n * 2 + 1)) }
        var channels: [StereoPair?] = feeds
        channels[taken] = nil
        return MixerProfile(model: .djm900nxs, master: feeds[taken], channels: channels, recordChannel: taken)
    }

    /// `recordChannel` only matters for mixers that give up a channel to record.
    public static func of(_ model: Model, recordChannel: Int = 3) -> MixerProfile {
        switch model {
        case .xone96: .xone96
        case .djm900nxs: .djm900nxs(recordChannel: recordChannel)
        }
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
