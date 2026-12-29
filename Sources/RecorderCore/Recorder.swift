import CRealtime
import Foundation

public protocol AudioInput: AnyObject {
    var session: CaptureSession { get }
    var sampleRate: Double { get }
    /// False once the device disappears or changes sample rate.
    var isHealthy: Bool { get }
    var bitDepth: Int { get }
    var bestBitDepth: Int { get }
    var meters: MeterBank? { get }
    func close()
}

public extension AudioInput {
    var meters: MeterBank? { nil }
}

/// Everything the app does, minus the interface. Use from one thread; call checkHealth() about once a second.
public final class Recorder {
    /// Stop while there's still room to finalise the file.
    public static let reserveBytes: Int64 = 500_000_000

    private let folder: URL
    private let freeBytes: () -> Int64
    private let openInput: () throws -> AudioInput?
    private var lastCallbacks: UInt64 = 0
    private var stalledChecks = 0

    /// Used in messages.
    public var mixerName = "Xone:96"
    public private(set) var input: AudioInput?
    /// The user pressed Record. Stays true through a disconnect, so recording resumes by itself.
    public private(set) var wantsRecording = false
    public private(set) var currentFile: URL?
    /// Files from the current or most recent set. More than one if it was interrupted.
    public private(set) var files: [URL] = []
    private var connectionError: String? // cleared as soon as a connection succeeds
    private var notes: [String] = []     // what happened during the current set
    private var finishedSeconds: Double = 0
    private var finishedClipped: UInt64 = 0
    private var clippedAtStart: UInt64 = 0
    /// The last input stopped delivering audio, so the next one has to prove itself.
    private var stalled = false

    public init(folder: URL = Library.folder, freeBytes: (() -> Int64)? = nil,
                openInput: @escaping () throws -> AudioInput?) {
        self.folder = folder
        self.freeBytes = freeBytes ?? { Library.freeBytes(at: folder) }
        self.openInput = openInput
    }

    public var isWriting: Bool { currentFile != nil }

    public var problem: String? {
        let all = [connectionError].compactMap { $0 } + notes
        return all.isEmpty ? nil : all.joined(separator: "\n")
    }

    /// Clipped samples in the current or most recent set.
    public var clippedSamples: UInt64 {
        guard isWriting, let input else { return finishedClipped }
        return finishedClipped + input.session.stats.clippedSamples - clippedAtStart
    }

    public var elapsedSeconds: Double {
        guard isWriting, let input else { return finishedSeconds }
        return finishedSeconds + Double(input.session.framesWritten) / input.sampleRate
    }

    public var hoursLeft: Double {
        Double(max(0, freeBytes() - Recorder.reserveBytes)) / ((input?.sampleRate ?? 44100) * 6 * 3600)
    }

    public func record() {
        guard !wantsRecording else { return }
        connectionError = nil
        notes = []
        files = []
        finishedSeconds = 0
        finishedClipped = 0
        if input == nil { connect() }
        guard input != nil else {
            connectionError = connectionError ?? "\(mixerName) not found. Check the USB cable."
            return
        }
        wantsRecording = true
        startFile()
    }

    public func stop() {
        wantsRecording = false
        finishFile()
    }

    /// Reopens the input, for example to pick up a better format.
    public func reconnect() {
        guard !wantsRecording else { return }
        disconnect()
        connectionError = nil // it may have been about another mixer
        connect()
    }

    public func checkHealth() {
        if let input {
            let callbacks = input.session.stats.callbacks
            stalledChecks = callbacks == lastCallbacks ? stalledChecks + 1 : 0
            lastCallbacks = callbacks
            if !input.isHealthy || stalledChecks >= 3 {
                if stalledChecks >= 3 { stalled = true }
                let wasWriting = isWriting
                finishFile()
                disconnect()
                if wasWriting { note("The mixer was interrupted. Recording resumes in a new file when it's back.") }
            }
        }
        if input == nil { connect() }
        if isWriting, input?.session.writeFailed == true {
            wantsRecording = false
            finishFile()
        }
        if isWriting, freeBytes() < Recorder.reserveBytes {
            wantsRecording = false
            finishFile()
            note("Stopped because the disk is almost full. Your recording is saved.")
        }
        if wantsRecording, !isWriting, let input, !stalled || input.session.stats.callbacks > 0 { startFile() }
    }

    public func shutdown() {
        stop()
        disconnect()
    }

    private func note(_ text: String) {
        guard !notes.contains(text) else { return }
        notes = Array((notes + [text]).suffix(5))
    }

    private func connect() {
        do {
            input = try openInput()
            if input != nil { connectionError = nil }
        } catch { connectionError = error.localizedDescription }
        lastCallbacks = 0
        stalledChecks = 0
    }

    private func disconnect() {
        input?.close()
        input = nil
    }

    private func startFile() {
        guard let input else { return }
        do {
            guard freeBytes() > Recorder.reserveBytes else {
                throw RecorderError("Not enough disk space to record. Free up some space first.")
            }
            let url = try Library.newFileURL(in: folder)
            let store = try FileStore(creating: url)
            let writer: WAVWriter
            do { writer = try WAVWriter(store: store, sampleRate: input.sampleRate) }
            catch {
                try? FileManager.default.removeItem(at: url) // ours: FileStore just created it
                throw error
            }
            input.session.startRecording(to: writer)
            clippedAtStart = input.session.stats.clippedSamples
            stalled = false
            currentFile = url
            files.append(url)
        } catch {
            wantsRecording = false
            note(error.localizedDescription)
        }
    }

    private func finishFile() {
        guard let url = currentFile, let input, let r = input.session.stopRecording() else { return }
        currentFile = nil
        finishedSeconds += Double(r.frames) / input.sampleRate
        finishedClipped += r.clippedSamples
        if r.frames == 0 { // nothing was heard: don't leave an empty file behind
            try? FileManager.default.removeItem(at: url)
            files.removeAll { $0 == url }
        }
        if let e = r.error {
            let kept = r.frames > 0 ? " Audio up to that point was kept." : ""
            note("Recording stopped early: \(e.localizedDescription).\(kept)")
        }
        if r.lostFrames > 0 {
            note(String(format: "%.0f ms of audio was lost during this take.", max(1, Double(r.lostFrames) / input.sampleRate * 1000)))
        }
    }
}
