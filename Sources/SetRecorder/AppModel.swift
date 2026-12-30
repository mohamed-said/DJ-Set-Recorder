import AppKit
import AVFoundation
import RecorderCore

/// Kept apart from AppModel so that meter updates don't redraw the menu bar ten times a second.
@MainActor final class MeterModel: ObservableObject {
    @Published var snapshot = MeterBank.Snapshot()
    @Published var available = false
    @Published var controls = [ChannelControls](repeating: .init(), count: 4)
    @Published var mixPeak = MixPeak()
    /// Since the app opened. Nothing resets it; it only goes up.
    @Published var everPeak = MixPeak()
}

@MainActor final class AppModel: ObservableObject {
    static let shared = AppModel()
    let meterModel = MeterModel()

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
    /// Nil follows the system until the button is first used.
    @Published private(set) var dark: Bool?

    /// Shared with the closure that opens the input.
    private final class Selection {
        var profile: MixerProfile
        init() {
            let d = UserDefaults.standard
            let model = d.string(forKey: "mixer").flatMap(MixerProfile.Model.init) ?? .xone96
            profile = .of(model, recordChannel: d.object(forKey: "recordChannel") as? Int ?? 3)
        }
    }

    @Published private(set) var profile: MixerProfile
    private let selection: Selection
    private let recorder: Recorder
    private var midi: MIDIMonitor?

    /// Writes down what the players played, beside the recording.
    @Published var tracklistEnabled = UserDefaults.standard.object(forKey: "tracklist") as? Bool ?? true {
        didSet { UserDefaults.standard.set(tracklistEnabled, forKey: "tracklist") }
    }
    @Published private(set) var tracklistStatus = ""
    @Published private(set) var tracklistLines: [String] = []
    private var link: DJLinkMonitor?

    /// A text file that is rewritten when its contents change.
    private struct NoteFile {
        var url: URL?
        var written = ""
    }

    /// A tracklist and the file it goes to.
    private struct Log {
        var list = Tracklist()
        var file = NoteFile()
    }
    /// The current or last recording, timed by position in the audio.
    private var setLog = Log()
    /// Everything since the app opened, recording or not, timed by the time of day.
    private var sessionLog = Log()
    /// Every time the master clipped since the app opened.
    @Published private(set) var clips = ClipLog()
    private var sessionClipsFile = NoteFile()
    private var setClipsFile = NoteFile()
    private let sessionName: String = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm"
        return f.string(from: Date()) + " Session"
    }()
    /// Keeps macOS from slowing the app down while it follows the players.
    private var following: NSObjectProtocol?
    private var wasRecording = false
    /// True after a set, so that what plays next doesn't count towards it.
    private var mixPeakHeld = false

    private init() {
        let selection = Selection()
        self.selection = selection
        profile = selection.profile
        recorder = Recorder {
            guard let d = AudioDevice.find(selection.profile) else { return nil }
            d.raiseBitDepthIfIdle()
            return try LiveInput(device: d, profile: selection.profile)
        }
        recorder.mixerName = profile.name
    }

    var recordChannel: Int {
        profile.recordChannel ?? UserDefaults.standard.object(forKey: "recordChannel") as? Int ?? 3
    }

    func select(_ model: MixerProfile.Model) {
        UserDefaults.standard.set(model.rawValue, forKey: "mixer")
        apply(.of(model, recordChannel: recordChannel))
    }

    func selectRecordChannel(_ channel: Int) {
        UserDefaults.standard.set(channel, forKey: "recordChannel")
        apply(.of(profile.model, recordChannel: channel))
    }

    /// The mixer can't be changed while recording: it would cut the set.
    private func apply(_ new: MixerProfile) {
        guard !recorder.wantsRecording, new != profile else { return }
        profile = new
        selection.profile = new
        recorder.mixerName = new.name
        startMIDI()
        if timer != nil { recorder.reconnect(); refresh(); refreshMeters() }
    }

    private func startMIDI() {
        midi?.close()
        midi = nil
        meterModel.controls = .init(repeating: .init(), count: 4)
        guard let numbers = ChannelControls.numbers(for: profile.model) else { return }
        let profile = profile
        midi = MIDIMonitor(numbers: numbers) { profile.matches(deviceName: $0) }
    }
    private var timer: Timer?
    private var ticks = 0
    private var lastSignal = Date()
    private var activity: NSObjectProtocol?

    func start() {
        dark = UserDefaults.standard.object(forKey: "dark") as? Bool
        applyAppearance()
        hoursLeft = recorder.hoursLeft // known even while permission is pending or denied
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            DispatchQueue.main.async { ok ? self.begin() : (self.micDenied = true) }
        }
    }

    private func begin() {
        guard timer == nil else { return }
        link = DJLinkMonitor()
        startMIDI()
        recorder.checkHealth()
        refresh()
        let t = Timer(timeInterval: 0.1, repeats: true) { _ in MainActor.assumeIsolated { self.tick() } }
        RunLoop.main.add(t, forMode: .common) // keeps running while menus are open
        timer = t
    }

    func toggle() {
        guard timer != nil else { return }
        collectClips() // while it's still known whether they were recorded
        if recorder.wantsRecording {
            updateMixPeak()
            mixPeakHeld = true
            recorder.stop()
        } else {
            resetMixPeak()
            recorder.record()
            lastSignal = Date()
        }
        refresh()
        updateTracklist()
    }

    var isDark: Bool { dark ?? (NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) }

    func toggleAppearance() {
        dark = !isDark
        UserDefaults.standard.set(dark, forKey: "dark")
        applyAppearance()
    }

    private func applyAppearance() {
        NSApp.appearance = dark.map { NSAppearance(named: $0 ? .darkAqua : .aqua)! }
    }

    func resetMeter(_ channel: Int) { recorder.input?.meters?.reset(channel: channel); refreshMeters() }
    func resetMeters() { recorder.input?.meters?.resetAll(); refreshMeters() }

    func resetMixPeak() {
        updateMixPeak() // the all-time figure takes what's there first
        recorder.input?.meters?.resetMix()
        meterModel.mixPeak = MixPeak()
        mixPeakHeld = false
    }

    private func updateMixPeak() {
        guard let meters = recorder.input?.meters else { return }
        let reading = meters.snapshot().mix
        var ever = meterModel.everPeak
        ever.take(reading, at: Date().timeIntervalSinceReferenceDate)
        if ever != meterModel.everPeak { meterModel.everPeak = ever }
        guard !mixPeakHeld else { return }
        var peak = meterModel.mixPeak
        peak.take(reading, at: recorder.isWriting ? recorder.elapsedSeconds : nil)
        if peak != meterModel.mixPeak { meterModel.mixPeak = peak }
    }

    private func refreshMeters() {
        let bank = recorder.input?.meters
        let snapshot = bank?.snapshot() ?? MeterBank.Snapshot()
        if meterModel.available != (bank != nil) { meterModel.available = bank != nil }
        if meterModel.snapshot != snapshot { meterModel.snapshot = snapshot }
        let controls = midi?.controls ?? .init(repeating: .init(), count: 4)
        if meterModel.controls != controls { meterModel.controls = controls }
    }

    func raiseQuality() { recorder.reconnect(); refresh() }

    func showFiles() {
        let existing = (files + [setLog.file.url, setClipsFile.url].compactMap { $0 }).filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(existing); return }
        try? FileManager.default.createDirectory(at: Library.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Library.folder)
    }

    func shutdown() {
        timer?.invalidate()
        collectClips()
        if recorder.wantsRecording {
            updateMixPeak()
            mixPeakHeld = true
            recorder.stop()
        }
        updateTracklist()
        // Everything is saved. What's left is letting go of devices, and macOS can hold that
        // up for minutes, leaving an app that looks closed but isn't.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { _exit(0) }
        midi?.close()
        link?.shutdown()
        recorder.shutdown()
    }

    /// Called once a second, and when recording starts or stops.
    private func updateTracklist() {
        guard let link else { return }
        link.setListening(tracklistEnabled) // off leaves the network ports to other apps
        link.setJoined(tracklistEnabled)
        let seen = link.snapshot()
        let recordingNow = recorder.wantsRecording

        if recordingNow, !wasRecording { setLog = Log(); setClipsFile = NoteFile() }
        let ended = wasRecording && !recordingNow
        wasRecording = recordingNow

        if tracklistEnabled {
            sessionLog.list.update(at: Date().timeIntervalSinceReferenceDate, playing: seen.playing)
            // Positions in the audio, so they stand still while the mixer is away.
            if recordingNow, recorder.isWriting { setLog.list.update(at: recorder.elapsedSeconds, playing: seen.playing) }
        }
        setLog.list.name(seen.tracks)
        sessionLog.list.name(seen.tracks)
        clips.name(seen.tracks)

        var failure: String?
        // A finished set's file is left alone.
        if recordingNow || ended, let recording = recorder.files.first {
            failure = save(&setLog, beside: recording, footer: meterModel.mixPeak.summary)
        }
        let session = Library.folder.appendingPathComponent(sessionName)
        failure = save(&sessionLog, beside: session, stamp: Self.timeOfDay) ?? failure
        failure = saveClips(recording: recordingNow || ended ? recorder.files.first : nil, session: session) ?? failure

        let lines = recordingNow ? setLog.list.lines() : sessionLog.list.lines(stamp: Self.timeOfDay)
        if lines != tracklistLines { tracklistLines = lines }

        let count = seen.players.count
        let players = count == 1 ? "1 player" : "\(count) players"
        let status = failure ?? {
            switch seen.problem {
            case .portsInUse: "Another app (rekordbox?) is using the player network."
            case .noFreeNumber: "All four player numbers are taken, so track names can't be read."
            case .noAnswer: "Found \(players), but no track information is arriving, so nothing can be listed. Try the Quit button in the menu bar (closing the window isn't enough), then reopen the app."
            case .noNames: "Track names aren't coming through. If this stays, quit with the Quit button in the menu bar (closing the window isn't enough) and reopen the app."
            case nil where count == 0: "No players found. Check the cable, and Local Network access in System Settings."
            case nil: "Listening to \(players)."
            }
        }()
        if status != tracklistStatus { tracklistStatus = status }

        let busy = tracklistEnabled && count > 0
        if busy, following == nil {
            following = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                              reason: "Keeping the tracklist")
        } else if !busy, let f = following {
            ProcessInfo.processInfo.endActivity(f)
            following = nil
        }
    }

    private static func timeOfDay(_ t: Double) -> String {
        Date(timeIntervalSinceReferenceDate: t).formatted(date: .omitted, time: .shortened)
    }

    private func collectClips() {
        guard let taken = recorder.input?.meters?.takeClips(), !taken.isEmpty else { return }
        let seen = link?.snapshot() ?? DJLinkMonitor.Snapshot()
        let recorded = recorder.wantsRecording && recorder.isWriting
        let name = recorded ? recorder.files.first?.deletingPathExtension().lastPathComponent : nil
        for clip in taken {
            let time = recorded ? max(0, recorder.elapsedSeconds + clip.date.timeIntervalSinceNow) : nil
            clips.add(clip, playing: seen.playing, beats: seen.beats, loaded: seen.tracks, recording: name, recordingTime: time)
        }
    }

    /// Tracklists and clip lists are rewritten whole, so they're complete even after a
    /// crash, and names that arrive late are filled in. Returns what went wrong, if anything.
    private func save(_ log: inout Log, beside recording: URL, footer: String? = nil,
                      stamp: (Double) -> String = Tracklist.clock) -> String? {
        guard !log.list.entries.isEmpty else { return nil }
        let text = log.list.text(title: recording.deletingPathExtension().lastPathComponent, footer: footer, stamp: stamp)
        return write(text, to: &log.file, beside: recording, kind: "tracklist")
    }

    private func saveClips(recording: URL?, session: URL) -> String? {
        var failure: String?
        if let recording {
            let name = recording.deletingPathExtension().lastPathComponent
            let own = clips.moments.filter { $0.recording == name }
            if !own.isEmpty {
                failure = write(ClipLog.text(own, title: name), to: &setClipsFile, beside: recording, kind: "clips")
            }
        }
        if !clips.moments.isEmpty {
            failure = write(ClipLog.text(clips.moments, title: sessionName), to: &sessionClipsFile,
                            beside: session, kind: "clips") ?? failure
        }
        return failure
    }

    private func write(_ text: String, to file: inout NoteFile, beside recording: URL, kind: String) -> String? {
        guard text != file.written else { return nil }
        let url = file.url ?? Tracklist.url(for: recording, kind: kind)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            file.url = url
            file.written = text
            return nil
        } catch {
            return "Couldn't save the \(kind) file: \(error.localizedDescription)"
        }
    }

    private func tick() {
        ticks += 1
        collectClips()
        if ticks % 10 == 0 { recorder.checkHealth(); midi?.poll(); refresh(); updateMixPeak(); updateTracklist() }
        let p = recorder.input?.session.takePeaks() ?? (left: 0, right: 0)
        if max(p.left, p.right) > 0.001 { lastSignal = Date() } // -60 dBFS
        left = max(Self.db(p.left), left - 3)
        right = max(Self.db(p.right), right - 3)
        if recording { elapsed = recorder.elapsedSeconds }
        // Measuring carries on regardless; only draw when there's a window to see it.
        if NSApp.windows.contains(where: { $0.isVisible && $0.occlusionState.contains(.visible) }) { refreshMeters() }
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
                    w.append(profile.silenceHint)
                }
                // Normally the clip list says when and on what; this covers meters that didn't start.
                if recorder.clippedSamples > 0, i.meters == nil { w.append("The recording has clipped.") }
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
