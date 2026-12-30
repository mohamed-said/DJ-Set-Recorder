import AppKit
import RecorderCore
import SwiftUI

/// Everything at once, large enough to read from across the booth. Laid out at a fixed
/// width and then scaled, so it fills any screen without scrolling.
struct FullScreenView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meters: MeterModel
    let exit: () -> Void
    @State private var natural = CGSize(width: 1440, height: 900)

    var body: some View {
        GeometryReader { screen in
            content
                .frame(width: 1440)
                .fixedSize()
                .onGeometryChange(for: CGSize.self) { $0.size } action: { natural = $0 }
                .scaleEffect(min(screen.size.width / natural.width, screen.size.height / natural.height))
                .frame(width: screen.size.width, height: screen.size.height)
        }
    }

    private var content: some View {
        VStack(spacing: 18) {
            HStack(spacing: 32) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Circle().fill(model.recording ? .red : model.connected ? .green : .orange).frame(width: 14, height: 14)
                        Text(model.recording ? "Recording" : model.connected ? "Ready" : "Not connected")
                            .font(.title2.weight(.semibold))
                    }
                    Text(model.clock).font(.system(size: 104, weight: .medium, design: .rounded)).monospacedDigit()
                }
                .fixedSize()
                VStack(alignment: .leading, spacing: 10) {
                    Text("\(model.profile.model.menuName) · \(model.profile.model == .xone96 ? "Master" : "REC OUT") (\(model.profile.master.label))")
                        .font(.title3).foregroundStyle(.secondary)
                    MasterMeters(model: model).scaleEffect(y: 2).frame(height: 44)
                }
                RecordButton(model: model).frame(width: 190)
                Button(action: exit) { Image(systemName: "arrow.down.right.and.arrow.up.left").font(.title2) }
                    .keyboardShortcut(.cancelAction)
                    .help("Leave full screen (Esc)")
                    .accessibilityLabel("Leave full screen")
            }
            Notices(model: model)
            HStack(alignment: .top, spacing: 18) {
                VStack(spacing: 18) {
                    BandPanel(snapshot: meters.snapshot, mixPeak: meters.mixPeak, everPeak: meters.everPeak, reset: model.resetMixPeak)
                    ClipPanel(log: model.clips)
                    TracklistPanel(model: model, shown: 6)
                }
                ChannelPanel(profile: model.profile, snapshot: meters.snapshot, controls: meters.controls,
                             reset: model.resetMeter, resetAll: model.resetMeters)
                    .frame(width: 620)
            }
        }
        .padding(28)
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
