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
    @Environment(\.uiScale) private var scale
    @Environment(\.fills) private var fills
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10 * scale) { content }
            .padding(14 * scale)
            .frame(maxHeight: fills ? .infinity : nil, alignment: .top)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12 * scale))
    }
}

struct BandPanel: View {
    @Environment(\.uiScale) private var scale
    @Environment(\.fills) private var fills
    let snapshot: MeterBank.Snapshot
    let mixPeak: MixPeak
    let everPeak: MixPeak
    let reset: () -> Void

    var body: some View {
        Panel {
            HStack(alignment: .firstTextBaseline) {
                Text("Master by band").type(.headline)
                Text("last 30 s").type(.caption).foregroundStyle(.secondary)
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
        HStack(alignment: .firstTextBaseline, spacing: 8 * scale) {
            Text("Loudest in the mix").type(.callout).foregroundStyle(.secondary)
            Text(mixPeak.loudness.map { "\(signed($0)) LUFS" } ?? "—")
                .type(.title2, .semibold).monospacedDigit()
            if let at = mixPeak.loudnessAt {
                Text("at \(Tracklist.clock(at))").type(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer()
            if let p = mixPeak.peak {
                Text(p >= Level.clip ? "Highest peak: clipped" : "Highest peak \(signed(Double(Level.db(p)))) dB")
                    .type(.callout).monospacedDigit()
                    .foregroundStyle(p >= Level.clip ? Palette.bad : Color.secondary)
            }
            Button("Reset", action: reset).scaledButton(small: true)
        }
        .help("The loudest 3 seconds of the master over the whole recording. It resets when you start recording.")
    }

    private var everLoudest: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8 * scale) {
            Text("Loudest since the app opened").type(.callout).foregroundStyle(.secondary)
            Text(everPeak.loudness.map { "\(signed($0)) LUFS" } ?? "—")
                .type(.title3, .semibold).monospacedDigit()
            if let at = everPeak.loudnessAt {
                Text("at \(Date(timeIntervalSinceReferenceDate: at).formatted(date: .omitted, time: .shortened))")
                    .type(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer()
            if let p = everPeak.peak {
                Text(p >= Level.clip ? "Highest peak: clipped" : "Highest peak \(signed(Double(Level.db(p)))) dB")
                    .type(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .help("Only changes when it is beaten. Recording and Reset don't affect it.")
    }

    @ViewBuilder private var headroom: some View {
        if let h = snapshot.headroom {
            Text(h < 0.1 ? "No room left: the recording is clipping" : "\(signed(Double(h))) dB before the recording clips")
                .type(.callout, .semibold).monospacedDigit()
                .foregroundStyle(h < 1 ? Palette.bad : h < 4 ? Palette.warn : Palette.good)
                .help("Based on the highest master peak of the last 10 seconds")
        } else {
            Text("No signal on the master").type(.callout).foregroundStyle(.secondary)
        }
    }

    private func lane(_ name: String, _ range: String, _ color: Color, _ band: KeyPath<BandMeter.Block, Float>) -> some View {
        HStack(spacing: 10 * scale) {
            VStack(alignment: .leading) {
                Text(name).type(.callout, .semibold).foregroundStyle(color)
                Text(range).type(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 104 * scale, alignment: .leading)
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
            .frame(minHeight: 52 * scale, maxHeight: fills ? .infinity : 52 * scale)
            .background(Palette.well, in: RoundedRectangle(cornerRadius: 6 * scale))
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
                Text("Clips").type(.headline)
                Text("on the master, since the app opened").type(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(log.moments.count)").type(.title3, .semibold).monospacedDigit()
                    .foregroundStyle(log.moments.isEmpty ? Palette.good : Palette.bad)
            }
            if log.moments.isEmpty { Text("None so far").type(.callout).foregroundStyle(.secondary) }
            // Newest first; the file has them all.
            ForEach(log.moments.suffix(shown).reversed(), id: \.date) { moment in
                let lines = ClipLog.lines(moment)
                VStack(alignment: .leading, spacing: 1) {
                    Text(lines[0]).type(.callout, .medium).foregroundStyle(Palette.bad)
                    ForEach(lines.dropFirst(), id: \.self) {
                        Text($0).type(.callout).lineLimit(1).truncationMode(.middle)
                    }
                }
                .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// How to set up a mixer that needs it, and a warning for experimental ones.
struct SetupPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let profile = model.profile
        Panel {
            if profile.isExperimental {
                Text("Experimental: not yet tried on a real \(profile.name)")
                    .type(.headline).foregroundStyle(Palette.warn)
            }
            if let hint = profile.setupHint {
                Text(hint).type(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if let free = profile.recordChannel {
                Picker("Feed used for recording", selection: Binding(get: { free }, set: model.selectRecordChannel)) {
                    ForEach(0..<4) { Text("CH \($0 + 1)").tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(model.recording)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct TracklistPanel: View {
    @Environment(\.uiScale) private var scale
    @ObservedObject var model: AppModel
    var shown = 4

    var body: some View {
        Panel {
            HStack(alignment: .firstTextBaseline) {
                Text("Tracklist").type(.headline)
                Text(model.recording ? "this recording" : "since the app opened").type(.caption).foregroundStyle(.secondary)
                if model.tracklistEnabled, model.tracklistLines.count > shown {
                    Text("\(model.tracklistLines.count) tracks, scroll up for earlier ones").type(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                // A setting, not something to read from across the booth.
                if scale == 1 {
                    Toggle("Keep a tracklist", isOn: $model.tracklistEnabled)
                        .toggleStyle(.switch).controlSize(.small)
                }
            }
            if model.tracklistEnabled {
                Text(model.tracklistStatus).type(.callout).foregroundStyle(.secondary)
                TrackLines(lines: model.tracklistLines, shown: shown)
                Text("A track is listed once it has played for \(Int(Tracklist.minimum)) seconds without stopping.")
                    .type(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Every track, with room for `shown` of them. Stays on the newest one unless you have
/// scrolled back to look at earlier ones.
struct TrackLines: View {
    let lines: [String]
    let shown: Int
    @Environment(\.uiScale) private var scale
    @State private var contentHeight: CGFloat = 0
    @State private var following = true

    private struct Place: Equatable { var height, bottom: CGFloat }

    /// All lines are equally tall, so the room for `shown` of them follows from the total.
    private var height: CGFloat {
        let gap = 4 * scale
        guard lines.count > shown else { return contentHeight }
        return max(0, (contentHeight + gap) / CGFloat(lines.count) * CGFloat(shown) - gap)
    }

    var body: some View {
        if !lines.isEmpty {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4 * scale) {
                        // By position: the same track can be listed twice in one minute.
                        ForEach(lines.indices, id: \.self) { i in
                            Text(lines[i]).type(.callout).monospacedDigit().lineLimit(1).truncationMode(.tail)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: Place.self) {
                        Place(height: $0.size.height, bottom: $0.frame(in: .named("tracks")).maxY)
                    } action: { place in
                        // Only scrolling changes whether to follow, not a new line.
                        if place.height == contentHeight { following = place.bottom <= height + 4 * scale }
                        contentHeight = place.height
                    }
                }
                .coordinateSpace(.named("tracks"))
                .frame(height: height)
                .onChange(of: lines.count) { old, new in
                    if new < old { following = true } // another list, such as a new recording's
                    if following { toEnd(scroll) }
                }
                .onChange(of: height) { if following { toEnd(scroll) } }
                .onAppear { toEnd(scroll) }
            }
        }
    }

    /// Once the new line has been laid out.
    private func toEnd(_ scroll: ScrollViewProxy) {
        DispatchQueue.main.async { scroll.scrollTo(lines.count - 1, anchor: .bottom) }
    }
}

struct ChannelPanel: View {
    @Environment(\.uiScale) private var scale
    @Environment(\.fills) private var fills
    let profile: MixerProfile
    let snapshot: MeterBank.Snapshot
    let controls: [ChannelControls]
    let reset: (Int) -> Void
    let resetAll: () -> Void

    var body: some View {
        let comparisons = Comparison.of(snapshot.channels)
        Panel {
            HStack(alignment: .firstTextBaseline) {
                Text("Input channels").type(.headline)
                Text(profile.channelSource).type(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Reset maximums", action: resetAll).scaledButton()
            }
            HStack(alignment: .top, spacing: 10 * scale) {
                ForEach(0..<snapshot.channels.count, id: \.self) { i in
                    if profile.channels[i] == nil { unmetered(i) }
                    else { column(i, snapshot.channels[i], comparisons[i], estimate: isEstimate(i, comparisons[i])) }
                }
            }
            .fixedSize(horizontal: false, vertical: !fills) // equal columns, as tall as needed
            if let hint = profile.controlsHint, controls.allSatisfy({ $0 == ChannelControls() }) {
                Text(hint)
                    .type(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func column(_ i: Int, _ r: ChannelMeter.Reading, _ c: Comparison, estimate: Bool) -> some View {
        VStack(spacing: 5 * scale) {
            Text("CH \(i + 1)").type(.headline)
            GeometryReader { g in
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 4 * scale).fill(Palette.track)
                    Rectangle()
                        .fill(r.level >= 0.89 ? Palette.bad : r.level >= 0.5 ? Palette.warn : Palette.good)
                        .frame(height: g.size.height * height(r.level))
                    if let p = r.maxPeak {
                        Rectangle().fill(.primary).frame(height: 2 * scale)
                            .offset(y: -max(0, g.size.height * height(p) - 2 * scale))
                    }
                }
            }
            .frame(width: (fills ? 28 : 18) * scale)
            .frame(minHeight: 110 * scale, maxHeight: fills ? .infinity : 110 * scale)
            .accessibilityLabel("Channel \(i + 1) level")
            Text("Max peak").type(.caption).foregroundStyle(.secondary)
            Text(r.maxPeak.map { "\(signed(Double(Level.db($0)))) dB" } ?? "—")
                .type(.title3, .semibold).monospacedDigit()
            Text("Max loudness").type(.caption).foregroundStyle(.secondary)
            Text(r.loudness.map { "\(r.isEstimate ? "≈ " : "")\(signed($0)) LUFS" } ?? "—")
                .type(.title3, .semibold).monospacedDigit()
            Text(r.now.map { "Now \(signed($0))" } ?? "Now —")
                .type(.callout).monospacedDigit().foregroundStyle(.secondary)
            advice(c, estimate: estimate)
            if profile.reportsControls { positions(i < controls.count ? controls[i] : ChannelControls()) }
            Button("Reset") { reset(i) }.scaledButton(small: true)
                .accessibilityLabel("Reset channel \(i + 1)")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.vertical, 10 * scale)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: 10 * scale))
    }

    /// A channel whose feed carries the recording, or that the mixer doesn't send.
    private func unmetered(_ i: Int) -> some View {
        VStack(spacing: 8 * scale) {
            Text("CH \(i + 1)").type(.headline)
            Spacer()
            Text(i == profile.recordChannel ? "Used for recording" : "Not sent by the mixer").type(.callout, .medium)
            Text("Not metered").type(.caption)
            Spacer()
        }
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 10 * scale)
        .background(Palette.well.opacity(0.5), in: RoundedRectangle(cornerRadius: 10 * scale))
    }

    /// Where the knobs are, as a share of their travel. The mixer doesn't say what that is in dB.
    private func positions(_ c: ChannelControls) -> some View {
        func pct(_ v: UInt8?) -> String { v.map { "\(Int((Double($0) / 127 * 100).rounded()))%" } ?? "—" }
        let rows = [("Trim", c.trim), ("High", c.high), ("Mid", c.mid), ("Low", c.low), ("Fader", c.fader)]
        return Grid(horizontalSpacing: 10 * scale, verticalSpacing: scale) {
            ForEach(rows, id: \.0) { name, value in
                GridRow {
                    Text(name).foregroundStyle(.secondary).gridColumnAlignment(.leading)
                    Text(pct(value)).monospacedDigit().gridColumnAlignment(.trailing)
                }
            }
        }
        .type(.caption)
    }

    /// Whether this channel, or the one it is compared with, has been heard for under 3 seconds.
    private func isEstimate(_ i: Int, _ c: Comparison) -> Bool {
        switch c {
        case .matches(let other), .quieter(let other, _):
            snapshot.channels[i].isEstimate || snapshot.channels[other].isEstimate
        case .noSignal, .listening, .loudest: false
        }
    }

    private func advice(_ c: Comparison, estimate: Bool) -> some View {
        let (text, color): (String, Color) = switch c {
        case .noSignal: ("No signal", .secondary)
        case .listening: ("Listening…", .secondary)
        case .loudest: ("Loudest", Palette.good)
        case .matches(let other): ("\(estimate ? "About matches" : "Matches") CH \(other + 1)", Palette.good)
        case .quieter(let other, let db): (estimate ? "About \(Int(max(1, db.rounded()))) dB quieter than CH \(other + 1)"
                                       : "\(signed(db)) dB quieter than CH \(other + 1)", Palette.mid)
        }
        return Text(text).type(.callout, .medium).foregroundStyle(color)
            .lineLimit(2).multilineTextAlignment(.center).frame(height: 34 * scale)
    }
}
