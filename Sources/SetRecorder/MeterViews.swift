import AppKit
import RecorderCore
import SwiftUI

/// Colours that stay readable in both light and dark mode.
enum Palette {
    static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255,
                           blue: CGFloat(v & 255) / 255, alpha: 1)
        })
    }
    static let low = pair(0x1F5FD0, 0x5B9BFF)
    static let mid = pair(0x9A5700, 0xF2A93B)
    static let high = pair(0x55555F, 0xE9E9F0)
    static let good = pair(0x1D7A3A, 0x4CD471)
    static let warn = pair(0x8A6100, 0xFFD84A)
    static let bad = pair(0xC4231B, 0xFF6B63)
    static let panel = pair(0xF0F0F3, 0x2A2A2F)
    static let well = pair(0xFFFFFF, 0x1C1C20)
    static let track = pair(0xD6D6DC, 0x3A3A41)
}

func signed(_ v: Double) -> String {
    let t = String(format: "%.1f", v)
    return t.hasPrefix("-") ? "−" + t.dropFirst() : t
}

/// -48…0 dBFS mapped to 0…1.
private func height(_ linear: Float) -> CGFloat {
    CGFloat(max(0, min(1, (Level.db(linear) + 48) / 48)))
}

struct Panel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(14)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct BandPanel: View {
    let snapshot: MeterBank.Snapshot
    let mixPeak: MixPeak
    let everPeak: MixPeak
    let reset: () -> Void

    var body: some View {
        Panel {
            HStack(alignment: .firstTextBaseline) {
                Text("Master by band").font(.headline)
                Text("last 30 s").font(.caption).foregroundStyle(.secondary)
                Spacer()
                headroom
            }
            loudest
            everLoudest
            lane("High", "above 2.5 kHz", Palette.high, \.high)
            lane("Mid", "250 Hz – 2.5 kHz", Palette.mid, \.mid)
            lane("Low", "below 250 Hz", Palette.low, \.low)
        }
    }

    private var loudest: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Loudest in the mix").font(.callout).foregroundStyle(.secondary)
            Text(mixPeak.loudness.map { "\(signed($0)) LUFS" } ?? "—")
                .font(.title2.weight(.semibold)).monospacedDigit()
            if let at = mixPeak.loudnessAt {
                Text("at \(Tracklist.clock(at))").font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer()
            if let p = mixPeak.peak {
                Text(p >= Level.clip ? "Highest peak: clipped" : "Highest peak \(signed(Double(Level.db(p)))) dB")
                    .font(.callout).monospacedDigit()
                    .foregroundStyle(p >= Level.clip ? Palette.bad : Color.secondary)
            }
            Button("Reset", action: reset).controlSize(.small)
        }
        .help("The loudest 3 seconds of the master over the whole recording. It resets when you start recording.")
    }

    private var everLoudest: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Loudest since the app opened").font(.callout).foregroundStyle(.secondary)
            Text(everPeak.loudness.map { "\(signed($0)) LUFS" } ?? "—")
                .font(.title3.weight(.semibold)).monospacedDigit()
            if let at = everPeak.loudnessAt {
                Text("at \(Date(timeIntervalSinceReferenceDate: at).formatted(date: .omitted, time: .shortened))")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer()
            if let p = everPeak.peak {
                Text(p >= Level.clip ? "Highest peak: clipped" : "Highest peak \(signed(Double(Level.db(p)))) dB")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .help("Only changes when it is beaten. Recording and Reset don't affect it.")
    }

    @ViewBuilder private var headroom: some View {
        if let h = snapshot.headroom {
            Text(h < 0.1 ? "No room left: the recording is clipping" : "\(signed(Double(h))) dB before the recording clips")
                .font(.callout.weight(.semibold)).monospacedDigit()
                .foregroundStyle(h < 1 ? Palette.bad : h < 4 ? Palette.warn : Palette.good)
                .help("Based on the highest master peak of the last 10 seconds")
        } else {
            Text("No signal on the master").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func lane(_ name: String, _ range: String, _ color: Color, _ band: KeyPath<BandMeter.Block, Float>) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading) {
                Text(name).font(.callout.weight(.semibold)).foregroundStyle(color)
                Text(range).font(.caption2).foregroundStyle(.secondary)
            }
            .frame(width: 104, alignment: .leading)
            Canvas { g, size in
                let step = size.width / CGFloat(MeterBank.historyBlocks)
                let start = MeterBank.historyBlocks - snapshot.master.count
                var normal = Path(), clipped = Path()
                for (i, block) in snapshot.master.enumerated() {
                    let h = max(1, height(block[keyPath: band]) * (size.height - 4))
                    let bar = CGRect(x: CGFloat(start + i) * step, y: (size.height - h) / 2,
                                     width: max(1, step - 0.5), height: h)
                    if block.peak >= Level.clip { clipped.addRect(bar) } else { normal.addRect(bar) }
                }
                g.fill(normal, with: .color(color))
                g.fill(clipped, with: .color(Palette.bad))
            }
            .frame(height: 52)
            .background(Palette.well, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel("\(name) band over the last 30 seconds")
        }
    }
}

struct ClipPanel: View {
    let log: ClipLog
    var shown = 3

    var body: some View {
        Panel {
            HStack(alignment: .firstTextBaseline) {
                Text("Clips").font(.headline)
                Text("on the master, since the app opened").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(log.moments.count)").font(.title3.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(log.moments.isEmpty ? Palette.good : Palette.bad)
            }
            if log.moments.isEmpty { Text("None so far").font(.callout).foregroundStyle(.secondary) }
            // Newest first; the file has them all.
            ForEach(log.moments.suffix(shown).reversed(), id: \.date) { moment in
                let lines = ClipLog.lines(moment)
                VStack(alignment: .leading, spacing: 1) {
                    Text(lines[0]).font(.callout.weight(.medium)).foregroundStyle(Palette.bad)
                    ForEach(lines.dropFirst(), id: \.self) {
                        Text($0).font(.callout).lineLimit(1).truncationMode(.middle)
                    }
                }
                .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// How to set up a mixer that needs it, shown for experimental ones.
struct SetupPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let free = model.recordChannel
        let others = (1...4).filter { $0 != free + 1 }.map { "CH\($0)" }.joined(separator: ", ")
        Panel {
            Text("Experimental: not yet tried on a real \(model.profile.name)")
                .font(.headline).foregroundStyle(Palette.warn)
            Text("In Pioneer's settings utility, under Mixer Output, set \(others) to their Timecode input (CD/LINE or DIGITAL, matching how each player is connected) and CH\(free + 1) to REC OUT.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Picker("Feed used for recording", selection: Binding(get: { free }, set: model.selectRecordChannel)) {
                ForEach(0..<4) { Text("CH \($0 + 1)").tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(model.recording)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct TracklistPanel: View {
    @ObservedObject var model: AppModel
    var shown = 4

    var body: some View {
        Panel {
            HStack(alignment: .firstTextBaseline) {
                Text("Tracklist").font(.headline)
                Text(model.recording ? "this recording" : "since the app opened").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Toggle("Keep a tracklist", isOn: $model.tracklistEnabled)
                    .toggleStyle(.switch).controlSize(.small)
            }
            if model.tracklistEnabled {
                Text(model.tracklistStatus).font(.callout).foregroundStyle(.secondary)
                // The latest few; the file has them all.
                ForEach(model.tracklistLines.suffix(shown), id: \.self) {
                    Text($0).font(.callout).monospacedDigit().lineLimit(1).truncationMode(.tail)
                }
                Text("A track is listed once it has played for \(Int(Tracklist.minimum)) seconds without stopping.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ChannelPanel: View {
    let profile: MixerProfile
    let snapshot: MeterBank.Snapshot
    let controls: [ChannelControls]
    let reset: (Int) -> Void
    let resetAll: () -> Void

    var body: some View {
        let comparisons = Comparison.of(snapshot.channels)
        Panel {
            HStack(alignment: .firstTextBaseline) {
                Text("Input channels").font(.headline)
                Text("before gain, EQ and fader").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Reset maximums", action: resetAll)
            }
            HStack(alignment: .top, spacing: 10) {
                ForEach(0..<snapshot.channels.count, id: \.self) { i in
                    if profile.channels[i] == nil { unmetered(i) }
                    else { column(i, snapshot.channels[i], comparisons[i]) }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if profile.reportsControls && controls.allSatisfy({ $0 == ChannelControls() }) {
                Text("To see trim, EQ and fader positions, turn on MIDI on the mixer, then hold its START/STOP button for a second.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func column(_ i: Int, _ r: ChannelMeter.Reading, _ c: Comparison) -> some View {
        VStack(spacing: 5) {
            Text("CH \(i + 1)").font(.headline)
            GeometryReader { g in
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 4).fill(Palette.track)
                    Rectangle()
                        .fill(r.level >= 0.89 ? Palette.bad : r.level >= 0.5 ? Palette.warn : Palette.good)
                        .frame(height: g.size.height * height(r.level))
                    if let p = r.maxPeak {
                        Rectangle().fill(.primary).frame(height: 2)
                            .offset(y: -max(0, g.size.height * height(p) - 2))
                    }
                }
            }
            .frame(width: 18, height: 110)
            .accessibilityLabel("Channel \(i + 1) level")
            Text("Max peak").font(.caption2).foregroundStyle(.secondary)
            Text(r.maxPeak.map { "\(signed(Double(Level.db($0)))) dB" } ?? "—")
                .font(.title3.weight(.semibold)).monospacedDigit()
            Text("Max loudness").font(.caption2).foregroundStyle(.secondary)
            Text(r.maxLoudness.map { "\(signed($0)) LUFS" } ?? "—")
                .font(.title3.weight(.semibold)).monospacedDigit()
            advice(c)
            if profile.reportsControls { positions(i < controls.count ? controls[i] : ChannelControls()) }
            Button("Reset") { reset(i) }.controlSize(.small)
                .accessibilityLabel("Reset channel \(i + 1)")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.vertical, 10)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: 10))
    }

    /// The channel whose feed carries the recording.
    private func unmetered(_ i: Int) -> some View {
        VStack(spacing: 8) {
            Text("CH \(i + 1)").font(.headline)
            Spacer()
            Text("Used for recording").font(.callout.weight(.medium))
            Text("Not metered").font(.caption)
            Spacer()
        }
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 10)
        .background(Palette.well.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    /// Where the knobs are, as a share of their travel. The mixer doesn't say what that is in dB.
    private func positions(_ c: ChannelControls) -> some View {
        func pct(_ v: UInt8?) -> String { v.map { "\(Int((Double($0) / 127 * 100).rounded()))%" } ?? "—" }
        let rows = [("Trim", c.trim), ("High", c.high), ("Mid", c.mid), ("Low", c.low), ("Fader", c.fader)]
        return Grid(horizontalSpacing: 10, verticalSpacing: 1) {
            ForEach(rows, id: \.0) { name, value in
                GridRow {
                    Text(name).foregroundStyle(.secondary).gridColumnAlignment(.leading)
                    Text(pct(value)).monospacedDigit().gridColumnAlignment(.trailing)
                }
            }
        }
        .font(.caption)
    }

    private func advice(_ c: Comparison) -> some View {
        let (text, color): (String, Color) = switch c {
        case .noSignal: ("No signal", .secondary)
        case .listening: ("Listening…", .secondary)
        case .loudest: ("Loudest", Palette.good)
        case .matches(let other): ("Matches CH \(other + 1)", Palette.good)
        case .quieter(let other, let db): ("\(signed(db)) dB quieter than CH \(other + 1)", Palette.mid)
        }
        return Text(text).font(.callout.weight(.medium)).foregroundStyle(color)
            .lineLimit(2).multilineTextAlignment(.center).frame(height: 34)
    }
}
