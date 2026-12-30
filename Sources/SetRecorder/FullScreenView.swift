import AppKit
import RecorderCore
import SwiftUI

/// How full screen arranges itself on a screen of a given shape.
enum StageLayout {
    case tall, standard, wide

    init(_ screen: CGSize) {
        let aspect = screen.width / max(1, screen.height)
        self = aspect < 1.1 ? .tall : aspect < 2 ? .standard : .wide
    }

    /// The least room the layout needs at normal size.
    var needs: CGSize {
        switch self {
        case .tall: CGSize(width: 900, height: 1650)
        case .standard: CGSize(width: 1440, height: 1080)
        case .wide: CGSize(width: 2060, height: 900)
        }
    }
}

/// Everything at once, large enough to read from across the booth. Text and controls are
/// sized for the screen, and the meters stretch to use up what's left over.
struct FullScreenView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meters: MeterModel
    let exit: () -> Void

    var body: some View {
        GeometryReader { screen in
            let layout = StageLayout(screen.size)
            let scale = max(0.5, min(screen.size.width / layout.needs.width, screen.size.height / layout.needs.height))
            FullScreenContent(model: model, meters: meters, layout: layout, exit: exit)
                .environment(\.uiScale, scale)
                .environment(\.fills, true)
                .frame(width: screen.size.width, height: screen.size.height, alignment: .top)
        }
    }
}

private struct FullScreenContent: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meters: MeterModel
    let layout: StageLayout
    let exit: () -> Void
    @Environment(\.uiScale) private var scale

    var body: some View {
        VStack(spacing: 18 * scale) {
            header
            Notices(model: model).scaledButton()
            switch layout {
            case .tall:
                band
                channels
                clips
                tracks(10)
            case .standard:
                HStack(spacing: 18 * scale) {
                    VStack(spacing: 18 * scale) {
                        band
                        clips
                        tracks(6)
                    }
                    channels.frame(width: 620 * scale)
                }
            case .wide:
                HStack(spacing: 18 * scale) {
                    VStack(spacing: 18 * scale) {
                        band
                        clips
                    }
                    channels.frame(width: 620 * scale)
                    tracks(22).frame(width: 580 * scale)
                }
            }
        }
        .padding(28 * scale)
    }

    private var header: some View {
        HStack(spacing: (layout == .tall ? 20 : 32) * scale) {
            VStack(alignment: .leading, spacing: 2 * scale) {
                HStack(spacing: 8 * scale) {
                    Circle().fill(model.recording ? .red : model.connected ? .green : .orange)
                        .frame(width: 14 * scale, height: 14 * scale)
                    Text(model.recording ? "Recording" : model.connected ? "Ready" : "Not connected")
                        .type(.title2, .semibold)
                }
                Text(model.clock).font(.system(size: 104 * scale, weight: .medium, design: .rounded)).monospacedDigit()
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 10 * scale) {
                Text("\(model.profile.model.menuName) · \(model.profile.model == .xone96 ? "Master" : "REC OUT") (\(model.profile.master.label))")
                    .type(.title3).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                MasterMeters(model: model).environment(\.uiScale, 2 * scale) // twice as thick
            }
            RecordButton(model: model).frame(width: (layout == .tall ? 150 : 190) * scale)
            Button(action: exit) { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                .scaledButton()
                .keyboardShortcut(.cancelAction)
                .help("Leave full screen (Esc)")
                .accessibilityLabel("Leave full screen")
        }
    }

    private var band: some View {
        BandPanel(snapshot: meters.snapshot, mixPeak: meters.mixPeak, everPeak: meters.everPeak, reset: model.resetMixPeak)
    }

    private var channels: some View {
        ChannelPanel(profile: model.profile, snapshot: meters.snapshot, controls: meters.controls,
                     reset: model.resetMeter, resetAll: model.resetMeters)
    }

    /// Only as tall as its entries, so the band view gets the spare room.
    private var clips: some View {
        ClipPanel(log: model.clips, shown: layout == .wide ? 4 : 3).environment(\.fills, false)
    }

    private func tracks(_ count: Int) -> some View {
        TracklistPanel(model: model, shown: count).environment(\.fills, layout == .wide)
    }
}

/// Hands over the window a view ends up in.
struct WindowReader: NSViewRepresentable {
    let found: (NSWindow) -> Void

    private final class Probe: NSView {
        var found: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [found] in found?(window) }
        }
    }

    func makeNSView(context: Context) -> NSView {
        let view = Probe()
        view.found = found
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
