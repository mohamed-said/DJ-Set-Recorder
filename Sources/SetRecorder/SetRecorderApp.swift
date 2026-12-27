import AppKit
import Carbon.HIToolbox
import RecorderCore
import SwiftUI

@main struct SetRecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("Set Recorder", id: "main") { ContentView(model: model) }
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

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Circle().fill(model.connected ? .green : .orange).frame(width: 8, height: 8)
                Text(model.connected ? "Xone:96" : "Xone:96 not connected")
                Spacer()
                Text(model.format).foregroundStyle(.secondary)
            }
            .font(.callout)

            Text(model.clock).font(.system(size: 46, weight: .medium, design: .rounded)).monospacedDigit()

            VStack(spacing: 5) { Meter(db: model.left); Meter(db: model.right) }
                .accessibilityLabel("Input level")

            Button(action: model.toggle) {
                Label(model.recording ? "Stop" : "Record", systemImage: model.recording ? "stop.fill" : "circle.fill")
                    .font(.title2.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .foregroundStyle(.white)
                    .background(model.recording ? Color(white: 0.25) : .red, in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.micDenied || (!model.connected && !model.recording))
            .opacity(model.micDenied || (!model.connected && !model.recording) ? 0.4 : 1)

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

            Divider()
            HStack {
                Button(model.files.isEmpty || model.recording ? "Open Folder" : "Show Recording", action: model.showFiles)
                Spacer()
                Text(String(format: "%.0f h free", model.hoursLeft.rounded(.down))).foregroundStyle(.secondary)
                Button("Quit") { NSApp.terminate(nil) }
            }
            .font(.callout)
            Text(model.hotKeyFailed ? "The ⌃⌥⌘R shortcut isn't available" : "⌃⌥⌘R starts and stops from any app").font(.caption).foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(width: 320)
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
