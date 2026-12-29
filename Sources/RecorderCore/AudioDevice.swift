import CRealtime
import CoreAudio
import Foundation

public struct AudioDevice: Equatable {
    public let id: AudioObjectID

    static func address(_ s: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        .init(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func array<T>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, of: T.Type) -> [T] {
        var a = address(s, scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }
        size = UInt32(count * MemoryLayout<T>.stride) // never more than the buffer holds
        return [T](unsafeUninitializedCapacity: count) { buf, n in
            let ok = AudioObjectGetPropertyData(id, &a, 0, nil, &size, buf.baseAddress!) == noErr
            n = ok ? Int(size) / MemoryLayout<T>.stride : 0
        }
    }

    static func value<T>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ initial: T,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
        var a = address(s, scope), v = initial, size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) }
        return status == noErr ? v : nil
    }

    public static func all() -> [AudioDevice] {
        array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, of: AudioObjectID.self).map(AudioDevice.init)
    }

    /// The physical mixer, never an aggregate device that contains it.
    public static func find(_ profile: MixerProfile) -> AudioDevice? {
        all().filter {
            profile.matches(deviceName: $0.name) && !$0.isCombined && $0.inputChannels >= profile.inputsNeeded
                // A vendor driver, as Pioneer's is, may not report itself as plain USB.
                && (profile.model != .xone96 || $0.isUSB)
        }.sorted { $0.name < $1.name }.first
    }

    public static func xone96() -> AudioDevice? { find(.xone96) }

    public static func named(_ name: String) -> AudioDevice? { all().first { $0.name == name } }

    public var name: String {
        var a = AudioDevice.address(kAudioObjectPropertyName), v: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr else { return "" }
        return (v?.takeRetainedValue() as String?) ?? ""
    }
    public var transport: UInt32 { AudioDevice.value(id, kAudioDevicePropertyTransportType, UInt32(0)) ?? 0 }
    var isCombined: Bool { transport == kAudioDeviceTransportTypeAggregate || transport == kAudioDeviceTransportTypeVirtual }
    var isUSB: Bool { AudioDevice.value(id, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeUSB }
    public var isAlive: Bool { AudioDevice.value(id, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) == 1 }
    public var isInUse: Bool { AudioDevice.value(id, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) == 1 }
    public var sampleRate: Double { AudioDevice.value(id, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0 }

    private var inputStreams: [AudioStreamID] {
        AudioDevice.array(id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, of: AudioStreamID.self)
    }
    private func format(_ stream: AudioStreamID, _ s: AudioObjectPropertySelector) -> AudioStreamBasicDescription? {
        AudioDevice.value(stream, s, AudioStreamBasicDescription())
    }
    public var inputChannels: Int {
        inputStreams.reduce(0) { $0 + Int(format($1, kAudioStreamPropertyVirtualFormat)?.mChannelsPerFrame ?? 0) }
    }
    /// Bits per sample actually sent over USB.
    public var bitDepth: Int {
        Int(inputStreams.compactMap { format($0, kAudioStreamPropertyPhysicalFormat)?.mBitsPerChannel }.min() ?? 0)
    }

    private func bestFormat(_ stream: AudioStreamID) -> AudioStreamBasicDescription? {
        guard let now = format(stream, kAudioStreamPropertyPhysicalFormat) else { return nil }
        return AudioDevice.array(stream, kAudioStreamPropertyAvailablePhysicalFormats, of: AudioStreamRangedDescription.self)
            .filter {
                $0.mFormat.mFormatID == kAudioFormatLinearPCM
                    && $0.mFormat.mChannelsPerFrame == now.mChannelsPerFrame
                    && $0.mSampleRateRange.mMinimum <= now.mSampleRate && now.mSampleRate <= $0.mSampleRateRange.mMaximum
            }
            .map { var f = $0.mFormat; f.mSampleRate = now.mSampleRate; return f }
            .max { $0.mBitsPerChannel < $1.mBitsPerChannel }
    }
    public var bestBitDepth: Int { Int(inputStreams.compactMap { bestFormat($0)?.mBitsPerChannel }.min() ?? 0) }

    /// Switches to the highest bit depth at the current sample rate. Leaves a device alone if any app is using it.
    public func raiseBitDepthIfIdle() {
        guard !isInUse else { return }
        for s in inputStreams {
            guard let now = format(s, kAudioStreamPropertyPhysicalFormat), var best = bestFormat(s),
                  best.mBitsPerChannel > now.mBitsPerChannel else { continue }
            var a = AudioDevice.address(kAudioStreamPropertyPhysicalFormat)
            guard AudioObjectSetPropertyData(s, &a, 0, nil, UInt32(MemoryLayout.size(ofValue: best)), &best) == noErr else { continue }
            // The change is asynchronous.
            for _ in 0..<100 where format(s, kAudioStreamPropertyPhysicalFormat)?.mBitsPerChannel != best.mBitsPerChannel { usleep(10_000) }
        }
    }
}

/// A running audio device feeding a CaptureSession.
public final class LiveInput: AudioInput {
    public let device: AudioDevice
    public let sampleRate: Double
    public let session: CaptureSession
    private var procID: AudioDeviceIOProcID?
    /// Nil if the meters couldn't be started. Recording works either way.
    public private(set) var meters: MeterBank?
    private var meterProcs: [AudioDeviceIOProcID] = []

    private let layout: MixerProfile

    public convenience init(device: AudioDevice, profile: MixerProfile) throws {
        try self.init(device: device, left: profile.master.left, right: profile.master.right, layout: profile)
    }

    /// `left`/`right` are recorded; `layout` says what the meters listen to.
    public init(device: AudioDevice, left: UInt32, right: UInt32, layout: MixerProfile = .xone96) throws {
        self.layout = layout
        self.device = device
        let rate = device.sampleRate
        sampleRate = rate
        guard rate > 0, device.inputChannels > Int(max(left, right)) else {
            throw RecorderError("\(device.name) isn't ready.")
        }
        session = CaptureSession(left: left, right: right) { device.isAlive && device.sampleRate == rate }
        var status = AudioDeviceCreateIOProcID(device.id, rt_ioproc, UnsafeMutableRawPointer(session.capture), &procID)
        if status == noErr { status = AudioDeviceStart(device.id, procID) }
        if status != noErr {
            close()
            throw RecorderError("Couldn't start \(device.name) (Core Audio error \(status)).")
        }
        startMeters()
    }

    private func startMeters() {
        guard device.inputChannels >= layout.inputsNeeded else { return }
        let bank = MeterBank(sampleRate: sampleRate, layout: layout)
        meters = bank
        for capture in bank.captures {
            var p: AudioDeviceIOProcID?
            var status = AudioDeviceCreateIOProcID(device.id, rt_ioproc, UnsafeMutableRawPointer(capture), &p)
            if let p {
                meterProcs.append(p)
                if status == noErr { status = AudioDeviceStart(device.id, p) }
            }
            if status != noErr { return stopMeters() }
        }
    }

    private func stopMeters() {
        for p in meterProcs {
            AudioDeviceStop(device.id, p)
            AudioDeviceDestroyIOProcID(device.id, p)
        }
        meterProcs = []
        meters?.shutdown()
        meters = nil
    }

    public var isHealthy: Bool { !session.isHalted && device.isAlive && device.sampleRate == sampleRate }
    public var bitDepth: Int { device.bitDepth }
    public var bestBitDepth: Int { device.bestBitDepth }

    deinit { close() }

    public func close() {
        stopMeters()
        if let p = procID {
            AudioDeviceStop(device.id, p)
            AudioDeviceDestroyIOProcID(device.id, p)
            procID = nil
        }
        session.shutdown()
    }
}
