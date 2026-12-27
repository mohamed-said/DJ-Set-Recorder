import Foundation

public struct RecorderError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Where bytes go. A protocol so tests can simulate slow or full disks.
public protocol ByteStore: AnyObject {
    func write(_ bytes: UnsafeRawBufferPointer, at offset: UInt64) throws
    func sync() throws
    func close(finalSize: UInt64) throws
}

public final class FileStore: ByteStore {
    private var fd: Int32

    /// Fails rather than overwriting an existing file.
    public init(creating url: URL) throws {
        fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        if fd < 0 { throw FileStore.error("Couldn't create the recording") }
    }
    deinit { if fd >= 0 { Darwin.close(fd) } }

    static func error(_ what: String) -> RecorderError {
        RecorderError("\(what): \(String(cString: strerror(errno)))")
    }

    public func write(_ bytes: UnsafeRawBufferPointer, at offset: UInt64) throws {
        var done = 0
        while done < bytes.count {
            let n = pwrite(fd, bytes.baseAddress! + done, bytes.count - done, off_t(offset) + off_t(done))
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { throw FileStore.error("Couldn't write to disk") }
            done += n
        }
    }
    public func sync() throws {
        if fsync(fd) != 0 { throw FileStore.error("Couldn't save to disk") }
    }
    public func close(finalSize: UInt64) throws {
        guard fd >= 0 else { return }
        defer { Darwin.close(fd); fd = -1 }
        // Drops any half-written block left by a failed write.
        if ftruncate(fd, off_t(finalSize)) != 0 { throw FileStore.error("Couldn't finish the file") }
        try sync()
    }
}

/// 24-bit stereo WAV. The header is refreshed as we go, so a crash leaves a playable
/// file. Past 4 GB it becomes RF64, the standard large-file version of WAV.
public final class WAVWriter {
    static let headerSize: UInt64 = 80
    static let bytesPerFrame: UInt64 = 6

    private let store: ByteStore
    private let sampleRate: UInt32
    private let riffLimit: UInt64
    private var packed: [UInt8] = []
    private var framesAtHeader: UInt64 = 0
    private var framesAtSync: UInt64 = 0
    public private(set) var frames: UInt64 = 0

    public init(store: ByteStore, sampleRate: Double, riffLimit: UInt64 = UInt64(UInt32.max)) throws {
        self.store = store
        self.sampleRate = UInt32(sampleRate)
        self.riffLimit = riffLimit
        try writeHeader()
    }

    public func append(_ samples: UnsafeBufferPointer<Float>) throws {
        let count = samples.count
        if packed.count < count * 3 { packed = [UInt8](repeating: 0, count: count * 3) }
        try packed.withUnsafeMutableBytes { out in
            for i in 0..<count {
                let v = WAVWriter.int24(samples[i])
                out[i * 3] = UInt8(truncatingIfNeeded: v)
                out[i * 3 + 1] = UInt8(truncatingIfNeeded: v >> 8)
                out[i * 3 + 2] = UInt8(truncatingIfNeeded: v >> 16)
            }
            try store.write(UnsafeRawBufferPointer(rebasing: out[0..<(count * 3)]),
                            at: WAVWriter.headerSize + frames * WAVWriter.bytesPerFrame)
        }
        frames += UInt64(count / 2)
        if frames - framesAtHeader >= UInt64(sampleRate) { try writeHeader() }
        if frames - framesAtSync >= UInt64(sampleRate) * 5 {
            try store.sync()
            framesAtSync = frames
        }
    }

    public func finish() throws {
        var failure: Error?
        do { try writeHeader() } catch { failure = error }
        do { try store.close(finalSize: WAVWriter.headerSize + frames * WAVWriter.bytesPerFrame) }
        catch { failure = failure ?? error }
        if let failure { throw failure }
    }

    /// Exact for every 24-bit input value.
    @inline(__always) static func int24(_ x: Float) -> Int32 {
        guard x.isFinite else { return 0 }
        return Int32(max(-8_388_608, min(8_388_607, (x * 8_388_608).rounded())))
    }

    private func writeHeader() throws {
        let dataSize = frames * WAVWriter.bytesPerFrame
        let riffSize = WAVWriter.headerSize - 8 + dataSize
        let large = riffSize > riffLimit
        var h = Data()
        func tag(_ s: String) { h.append(contentsOf: s.utf8) }
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { h.append(contentsOf: $0) } }
        tag(large ? "RF64" : "RIFF"); put(large ? UInt32.max : UInt32(riffSize)); tag("WAVE")
        tag(large ? "ds64" : "JUNK"); put(UInt32(28))
        put(large ? riffSize : 0); put(large ? dataSize : 0); put(large ? frames : 0); put(UInt32(0))
        tag("fmt "); put(UInt32(16)); put(UInt16(1)); put(UInt16(2))
        put(sampleRate); put(sampleRate * 6); put(UInt16(6)); put(UInt16(24))
        tag("data"); put(large ? UInt32.max : UInt32(dataSize))
        precondition(h.count == Int(WAVWriter.headerSize))
        try h.withUnsafeBytes { try store.write($0, at: 0) }
        framesAtHeader = frames
    }
}
