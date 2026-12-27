import AppKit
import AVFoundation
import RecorderCore

@MainActor final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var recording = false
    @Published var waiting = false
    @Published var elapsed = 0.0
    @Published var left: Float = -90
    @Published var right: Float = -90
    @Published var warnings: [String] = []
    @Published var connected = false
    @Published var format = ""
    @Published var canRaiseQuality = false
    @Published var hoursLeft = 0.0
    @Published var files: [URL] = []
    @Published var micDenied = false
    @Published var hotKeyFailed = false

    private let recorder = Recorder {
        guard let d = AudioDevice.xone96() else { return nil }
        d.raiseBitDepthIfIdle()
        return try LiveInput(device: d, left: 10, right: 11) // zero-based, so USB 11/12
    }
    private var timer: Timer?
    private var ticks = 0
    private var lastSignal = Date()
    private var activity: NSObjectProtocol?

    func start() {
        hoursLeft = recorder.hoursLeft // known even while permission is pending or denied
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            DispatchQueue.main.async { ok ? self.begin() : (self.micDenied = true) }
        }
    }

    private func begin() {
        guard timer == nil else { return }
        recorder.checkHealth()
        refresh()
        let t = Timer(timeInterval: 0.1, repeats: true) { _ in MainActor.assumeIsolated { self.tick() } }
        RunLoop.main.add(t, forMode: .common) // keeps running while menus are open
        timer = t
    }

    func toggle() {
        guard timer != nil else { return }
        if recorder.wantsRecording {
            recorder.stop()
        } else {
            recorder.record()
            lastSignal = Date()
        }
        refresh()
    }

    func raiseQuality() { recorder.reconnect(); refresh() }

    func showFiles() {
        let existing = files.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(existing); return }
        try? FileManager.default.createDirectory(at: Library.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Library.folder)
    }

    func shutdown() { timer?.invalidate(); recorder.shutdown() }

    private func tick() {
        ticks += 1
        if ticks % 10 == 0 { recorder.checkHealth(); refresh() }
        let p = recorder.input?.session.takePeaks() ?? (left: 0, right: 0)
        if max(p.left, p.right) > 0.001 { lastSignal = Date() } // -60 dBFS
        left = max(Self.db(p.left), left - 3)
        right = max(Self.db(p.right), right - 3)
        if recording { elapsed = recorder.elapsedSeconds }
    }

    private static func db(_ v: Float) -> Float { v > 0 ? max(-90, 20 * log10(v)) : -90 }

    private func refresh() {
        recording = recorder.wantsRecording
        waiting = recorder.wantsRecording && !recorder.isWriting
        elapsed = recorder.elapsedSeconds
        files = recorder.files
        hoursLeft = recorder.hoursLeft
        connected = recorder.input != nil
        canRaiseQuality = false
        format = ""
        var w: [String] = []
        if let p = recorder.problem { w.append(p) }
        if let i = recorder.input {
            format = String(format: "%g kHz · 24-bit WAV", i.sampleRate / 1000)
            if i.bitDepth < i.bestBitDepth, i.bitDepth < 24 {
                canRaiseQuality = !recording
                w.append("The mixer is sending \(i.bitDepth)-bit audio because another app is using it.")
            }
            if recording {
                if Date().timeIntervalSince(lastSignal) > 15 {
                    w.append("No sound on USB 11/12. Check that the mixer's USB 11/12 switch is set to MST.")
                }
                if recorder.clippedSamples > 0 { w.append("The signal has clipped. Lower the channel levels.") }
            }
        }
        if hoursLeft < 3 { w.append(String(format: "Disk space for only %.1f hours.", hoursLeft)) }
        warnings = w

        if recording, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Recording a DJ set")
        } else if !recording, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    var clock: String {
        let s = Int(elapsed)
        return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}
