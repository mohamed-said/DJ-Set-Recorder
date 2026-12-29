import AppKit
import Carbon.HIToolbox
import RecorderCore
import SwiftUI

@main struct SetRecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("Set Recorder", id: "main") { MainView(model: model, meters: model.meterModel) }
            .windowResizability(.contentSize)
        MenuBarExtra {
            ContentView(model: model)
        } label: {
            if model.recording {
                Image(systemName: model.warnings.isEmpty ? "record.circle.fill" : "exclamationmark.triangle.fill")
                Text(model.clock)
            } else {
                Image(systemName: "record.circle")
            }
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hotKey: EventHotKeyRef?

    func applicationDidFinishLaunching(_ n: Notification) {
        MainActor.assumeIsolated { AppModel.shared.start() }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let handled = InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            MainActor.assumeIsolated { AppModel.shared.toggle() }
            return noErr
        }, 1, &spec, nil, nil)
        let registered = RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(controlKey | optionKey | cmdKey),
                            EventHotKeyID(signature: 0x5345_5452, id: 1), GetApplicationEventTarget(), 0, &hotKey)
        MainActor.assumeIsolated { AppModel.shared.hotKeyFailed = handled != noErr || registered != noErr }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard AppModel.shared.recording else { return .terminateNow }
            let a = NSAlert()
            a.messageText = "You're still recording"
            a.informativeText = "Quitting stops the recording and saves it."
            a.addButton(withTitle: "Keep Recording")
            a.addButton(withTitle: "Stop and Quit")
            NSApp.activate(ignoringOtherApps: true)
            return a.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
        }
    }

    func applicationWillTerminate(_ n: Notification) { MainActor.assumeIsolated { AppModel.shared.shutdown() } }
}

struct StatusRow: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack {
            Circle().fill(model.connected ? .green : .orange).frame(width: 8, height: 8)
            Menu(model.connected ? model.profile.model.menuName : "\(model.profile.model.menuName) · not connected") {
                Picker("Mixer", selection: Binding(get: { model.profile.model }, set: model.select)) {
                    ForEach(MixerProfile.Model.allCases) { Text($0.menuName).tag($0) }
                }
                .pickerStyle(.inline)
            }
            .fixedSize()
            .disabled(model.recording)
            .help(model.recording ? "Stop recording to change mixer" : "Choose your mixer")
            Spacer()
            Text(model.format).foregroundStyle(.secondary)
            Button(action: model.toggleAppearance) {
                Image(systemName: model.isDark ? "sun.max" : "moon")
            }
            .help(model.isDark ? "Switch to light mode" : "Switch to dark mode")
            .accessibilityLabel(model.isDark ? "Switch to light mode" : "Switch to dark mode")
        }
        .font(.callout)
    }
}

struct MasterMeters: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 5) { Meter(db: model.left); Meter(db: model.right) }
            .accessibilityLabel("Master level")
    }
}

struct RecordButton: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let off = model.micDenied || (!model.connected && !model.recording)
        Button(action: model.toggle) {
            Label(model.recording ? "Stop" : "Record", systemImage: model.recording ? "stop.fill" : "circle.fill")
                .font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 52)
                .foregroundStyle(.white)
                .background(model.recording ? Color(white: 0.35) : .red, in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(off)
        .opacity(off ? 0.4 : 1)
    }
}

struct Notices: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if model.waiting { Text("Waiting for the mixer…").foregroundStyle(.orange) }

        if model.micDenied {
            Text("macOS is blocking audio input. Allow Set Recorder under Microphone, then reopen the app.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Privacy Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            }
        }

        ForEach(model.warnings, id: \.self) { w in
            Label(w, systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        if model.canRaiseQuality {
            Button("I've quit the other app, switch to full quality", action: model.raiseQuality)
        }
    }
}

struct Footer: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Divider()
        HStack {
            Button(model.files.isEmpty || model.recording ? "Open Folder" : "Show Recording", action: model.showFiles)
            Spacer()
            Text(String(format: "%.0f h free", model.hoursLeft.rounded(.down))).foregroundStyle(.secondary)
            Button("Quit") { NSApp.terminate(nil) }
        }
        .font(.callout)
        Text(model.hotKeyFailed ? "The ⌃⌥⌘R shortcut isn't available" : "⌃⌥⌘R starts and stops from any app")
            .font(.caption).foregroundStyle(.secondary)
    }
}

/// The compact panel under the menu bar icon.
struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            StatusRow(model: model)
            Text(model.clock).font(.system(size: 46, weight: .medium, design: .rounded)).monospacedDigit()
            MasterMeters(model: model)
            RecordButton(model: model)
            Notices(model: model)
            Footer(model: model)
        }
        .padding(18)
        .frame(width: 320)
    }
}

/// The full window, with band and channel meters.
struct MainView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meters: MeterModel
    /// What the current layout needs. The window follows it.
    @State private var contentHeight: CGFloat = 860

    /// Scrolls only if the layout is taller than the screen.
    private var height: CGFloat {
        min(contentHeight, (NSScreen.main?.visibleFrame.height ?? 900) - 32) // 32: title bar
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                StatusRow(model: model)
                HStack(spacing: 18) {
                    Text(model.clock).font(.system(size: 46, weight: .medium, design: .rounded)).monospacedDigit()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(model.profile.model == .xone96 ? "Master" : "REC OUT") (\(model.profile.master.label))").font(.caption).foregroundStyle(.secondary)
                        MasterMeters(model: model)
                    }
                    RecordButton(model: model).frame(width: 150)
                }
                Notices(model: model)
                if model.profile.isExperimental { SetupPanel(model: model) }
                BandPanel(snapshot: meters.snapshot, mixPeak: meters.mixPeak, reset: model.resetMixPeak)
                ChannelPanel(profile: model.profile, snapshot: meters.snapshot, controls: meters.controls,
                             reset: model.resetMeter, resetAll: model.resetMeters)
                if model.connected && !meters.available {
                    Text("The band and channel meters couldn't start. Recording still works.")
                        .font(.callout).foregroundStyle(.orange)
                }
                TracklistPanel(model: model)
                Footer(model: model)
            }
            .padding(18)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .frame(width: 760, height: height)
        // Growing downwards can push the bottom behind the Dock, so move the window up.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
            guard let w = note.object as? NSWindow, w.title == "Set Recorder",
                  let visible = w.screen?.visibleFrame, w.frame.minY < visible.minY else { return }
            w.setFrameOrigin(NSPoint(x: w.frame.minX, y: visible.minY))
        }
    }
}

struct Meter: View {
    let db: Float

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(db > -1 ? .red : db > -6 ? .yellow : .green)
                    .frame(width: g.size.width * CGFloat(max(0, min(1, (db + 60) / 60))))
            }
        }
        .frame(height: 8)
    }
}
