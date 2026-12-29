import CoreMIDI
import Foundation

/// Knob and fader positions of one channel, 0...127. Nil until the mixer reports it.
public struct ChannelControls: Equatable {
    public var trim, high, mid, low, fader: UInt8?
    public init() {}

    /// From the "List of MIDI Messages" in the DJM-900 nexus manual: controller numbers for channels 1-4.
    static let djm900nxs: [(WritableKeyPath<ChannelControls, UInt8?>, [UInt8])] = [
        (\.trim, [0x01, 0x06, 0x0C, 0x50]),
        (\.high, [0x02, 0x07, 0x0E, 0x51]),
        (\.mid, [0x03, 0x08, 0x0F, 0x5C]),
        (\.low, [0x04, 0x09, 0x15, 0x52]),
        (\.fader, [0x11, 0x12, 0x13, 0x14]),
    ]

    /// Applies one MIDI message. Anything but a known control change is ignored.
    public static func apply(status: UInt8, controller: UInt8, value: UInt8, to channels: inout [ChannelControls]) {
        guard status & 0xF0 == 0xB0, value < 128 else { return } // any MIDI channel
        for (path, numbers) in djm900nxs {
            if let i = numbers.firstIndex(of: controller), channels.indices.contains(i) {
                channels[i][keyPath: path] = value
                return
            }
        }
    }
}

/// Listens to a mixer's MIDI output. It only ever receives; nothing is sent to the mixer.
public final class MIDIMonitor {
    private let matches: (String) -> Bool
    private let lock = NSLock() // guards `channels`
    private var channels = [ChannelControls](repeating: .init(), count: 4)
    private var client = MIDIClientRef(), port = MIDIPortRef()
    private var source = MIDIEndpointRef()

    public init?(sourceNamed matches: @escaping (String) -> Bool) {
        self.matches = matches
        guard MIDIClientCreateWithBlock("Set Recorder" as CFString, &client, nil) == noErr else { return nil }
        // The block must not keep self alive, or close() would never be reached from deinit.
        let status = MIDIInputPortCreateWithProtocol(client, "In" as CFString, ._1_0, &port) { [weak self] list, _ in
            self?.receive(list)
        }
        guard status == noErr else { MIDIClientDispose(client); return nil }
        poll()
    }

    deinit { close() }

    public func close() {
        if client != 0 { MIDIClientDispose(client) } // also disposes the port
        client = 0
    }

    public var controls: [ChannelControls] {
        lock.lock(); defer { lock.unlock() }
        return channels
    }

    /// Connects when the mixer appears and forgets its positions when it goes. Call about once a second.
    public func poll() {
        guard client != 0 else { return }
        let found = (0..<MIDIGetNumberOfSources()).map { MIDIGetSource($0) }.first { endpoint in
            var name: Unmanaged<CFString>?
            guard MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &name) == noErr,
                  let text = name?.takeRetainedValue() as String? else { return false }
            return matches(text)
        } ?? 0
        guard found != source else { return }
        if source != 0 { MIDIPortDisconnectSource(port, source) }
        lock.lock(); channels = .init(repeating: .init(), count: 4); lock.unlock()
        source = found
        if source != 0, MIDIPortConnectSource(port, source, nil) != noErr { source = 0 }
    }

    private func receive(_ list: UnsafePointer<MIDIEventList>) {
        lock.lock(); defer { lock.unlock() }
        for packet in list.unsafeSequence() {
            for word in packet.words() where word >> 28 == 0x2 { // MIDI 1.0 channel voice
                ChannelControls.apply(status: UInt8(truncatingIfNeeded: word >> 16),
                                      controller: UInt8(truncatingIfNeeded: word >> 8),
                                      value: UInt8(truncatingIfNeeded: word), to: &channels)
            }
        }
    }
}
