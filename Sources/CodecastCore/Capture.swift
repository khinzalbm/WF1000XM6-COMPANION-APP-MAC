import AVFoundation
import CoreAudio
import Foundation
import Synchronization

public struct AudioError: Error, CustomStringConvertible {
    public var description: String
}

func audioProperty<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                      scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ initial: T) -> T? {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var value = initial, size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
    return status == noErr ? value : nil
}

public enum OutputDevice {
    public static var current: AudioObjectID? {
        audioProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)).flatMap { $0 == 0 ? nil : $0 }
    }
    static func uid(_ d: AudioObjectID) -> String? {
        audioProperty(d, kAudioDevicePropertyDeviceUID, nil as Unmanaged<CFString>?)??.takeRetainedValue() as String?
    }
    static func rate(_ d: AudioObjectID) -> Double? { audioProperty(d, kAudioDevicePropertyNominalSampleRate, Float64(0)) }

    /// Gain the Mac's volume keys ask for on this device, so they keep working while we stream.
    static func gain(_ d: AudioObjectID) -> Float {
        if let m = audioProperty(d, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput, UInt32(0)), m != 0 { return 0 }
        guard let v = audioProperty(d, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput, Float32(0))
        else { return 1 }
        let x = min(max(v, 0), 1)
        return x * x        // half the slider is -12 dB, a third about -20 dB
    }

    /// Mutes the device: when headphones drop out unexpectedly, sound must not jump to the speakers.
    public static func muteCurrent() {
        guard let d = current else { return }
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var on: UInt32 = 1
        AudioObjectSetPropertyData(d, &a, 0, nil, 4, &on)
    }
}

/// Single-producer single-consumer ring of interleaved stereo frames.
final class StereoRing: @unchecked Sendable {
    private let data: UnsafeMutablePointer<Float>
    private let capacity: Int
    private let head = Atomic<Int>(0), tail = Atomic<Int>(0)
    init(frames: Int) { capacity = frames; data = .allocate(capacity: frames * 2); data.initialize(repeating: 0, count: frames * 2) }
    deinit { data.deallocate() }
    var count: Int { head.load(ordering: .acquiring) - tail.load(ordering: .acquiring) }

    func write(frames: Int, _ sample: (Int, Int) -> Float) {
        let h = head.load(ordering: .relaxed)
        let n = min(frames, capacity - (h - tail.load(ordering: .acquiring)))
        for f in 0..<max(n, 0) {
            let i = (h + f) % capacity * 2
            data[i] = sample(f, 0); data[i + 1] = sample(f, 1)
        }
        head.store(h + max(n, 0), ordering: .releasing)
    }
    func read(_ out: UnsafeMutablePointer<Float>, frames: Int) -> Bool {
        let t = tail.load(ordering: .relaxed)
        guard head.load(ordering: .acquiring) - t >= frames else { return false }
        for f in 0..<frames {
            let i = (t + f) % capacity * 2
            out[f * 2] = data[i]; out[f * 2 + 1] = data[i + 1]
        }
        tail.store(t + frames, ordering: .releasing)
        return true
    }
    func drop(_ frames: Int) { tail.store(tail.load(ordering: .relaxed) + min(frames, count), ordering: .releasing) }
}

/// Where the streamer gets its audio. It is also the stream's clock: a packet goes out when the
/// source has produced enough sound for it.
public protocol AudioSource: AnyObject {
    var sampleRate: Double { get }
    var availableFrames: Int { get }
    func read(_ out: UnsafeMutablePointer<Float>, frames: Int) -> Bool
    func drop(_ frames: Int)
    var gain: Float { get }
    /// The output device changed: make a new source.
    var isStale: Bool { get }
    func stop()
}

/// Everything the Mac plays, through a Core Audio process tap; the local speakers are muted while
/// it is read. No driver needed.
public final class SystemCapture: AudioSource, @unchecked Sendable {
    public let sampleRate: Double
    private let device: AudioObjectID
    private var tap = AudioObjectID(0), aggregate = AudioObjectID(0)
    private var proc: AudioDeviceIOProcID?
    private let ring: StereoRing
    private let gainBits = Atomic<UInt32>(0)
    private let stale = Atomic<Bool>(false)
    private var timer: DispatchSourceTimer?
    private var stopped = false

    public init() throws {
        guard let device = OutputDevice.current, let uid = OutputDevice.uid(device) else { throw AudioError(description: "The Mac has no sound output device") }
        self.device = device
        let d = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        d.name = "Codecast"; d.isPrivate = true; d.muteBehavior = .mutedWhenTapped
        var tapID = AudioObjectID(0)
        var status = AudioHardwareCreateProcessTap(d, &tapID)
        guard status == noErr else { throw AudioError(description: "macOS refused system audio capture (\(status))") }
        let spec: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Codecast capture", kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid, kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: d.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
        ]
        var agg = AudioObjectID(0)
        status = AudioHardwareCreateAggregateDevice(spec as CFDictionary, &agg)
        guard status == noErr, let rate = OutputDevice.rate(agg), rate > 0 else {
            AudioHardwareDestroyProcessTap(tapID)
            throw AudioError(description: "Could not set up audio capture (\(status))")
        }
        sampleRate = rate
        let ring = StereoRing(frames: Int(rate))
        self.ring = ring
        tap = tapID; aggregate = agg

        status = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, input, _, output, _ in
            for b in UnsafeMutableAudioBufferListPointer(output) { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            // The tap's stream comes after any inputs of the output device itself.
            guard let last = buffers.last, let p = last.mData?.assumingMemoryBound(to: Float.self) else { return }
            let ch = max(Int(last.mNumberChannels), 1), frames = Int(last.mDataByteSize) / 4 / ch
            if ch >= 2 { ring.write(frames: frames) { p[$0 * ch + $1] } }
            else if buffers.count >= 2, let l = buffers[buffers.count - 2].mData?.assumingMemoryBound(to: Float.self) {
                ring.write(frames: frames) { $1 == 0 ? l[$0] : p[$0] }
            } else { ring.write(frames: frames) { f, _ in p[f] } }
        }
        if status == noErr {
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var frames: UInt32 = 256
            AudioObjectSetPropertyData(agg, &a, 0, nil, 4, &frames)
            status = AudioDeviceStart(agg, proc)
        }
        guard status == noErr else { stop(); throw AudioError(description: "Could not start audio capture (\(status))") }
        poll()
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        t.schedule(deadline: .now(), repeating: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
        Log.write("capture: \(OutputDevice.uid(device) ?? "?") at \(rate) Hz")
    }

    private func poll() {
        gainBits.store(OutputDevice.gain(device).bitPattern, ordering: .relaxed)
        if OutputDevice.current != device || OutputDevice.rate(device) != sampleRate { stale.store(true, ordering: .relaxed) }
    }

    public var availableFrames: Int { ring.count }
    public func read(_ out: UnsafeMutablePointer<Float>, frames: Int) -> Bool { ring.read(out, frames: frames) }
    public func drop(_ frames: Int) { ring.drop(frames) }
    public var gain: Float { Float(bitPattern: gainBits.load(ordering: .relaxed)) }
    public var isStale: Bool { stale.load(ordering: .relaxed) }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        timer?.cancel()
        if let proc { AudioDeviceStop(aggregate, proc); AudioDeviceDestroyIOProcID(aggregate, proc) }
        AudioHardwareDestroyAggregateDevice(aggregate)
        AudioHardwareDestroyProcessTap(tap)
    }
    deinit { stop() }
}

/// Converts a source to the codec's sample rate when they differ.
final class RateAdapter {
    let source: AudioSource
    private let converter: AVAudioConverter?
    private let inFormat: AVAudioFormat, outFormat: AVAudioFormat
    private let inBuffer: AVAudioPCMBuffer, outBuffer: AVAudioPCMBuffer
    private var fifo: [Float] = []
    private let ratio: Double

    init(_ source: AudioSource, rate: Double) {
        self.source = source
        ratio = source.sampleRate / rate
        inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: source.sampleRate, channels: 2, interleaved: true)!
        outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true)!
        converter = source.sampleRate == rate ? nil : AVAudioConverter(from: inFormat, to: outFormat)
        converter?.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 128)!
        outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 1024)!
    }

    func read(_ out: UnsafeMutablePointer<Float>, frames: Int) -> Bool {
        guard let converter else { return source.read(out, frames: frames) }
        while fifo.count < frames * 2 {
            guard source.read(inBuffer.floatChannelData![0], frames: 128) else { return false }
            inBuffer.frameLength = 128
            var given = false
            converter.convert(to: outBuffer, error: nil) { [inBuffer] _, status in
                status.pointee = given ? .noDataNow : .haveData
                defer { given = true }
                return given ? nil : inBuffer
            }
            fifo.append(contentsOf: UnsafeBufferPointer(start: outBuffer.floatChannelData![0], count: Int(outBuffer.frameLength) * 2))
        }
        for i in 0..<frames * 2 { out[i] = fifo[i] }
        fifo.removeFirst(frames * 2)
        return true
    }
    var backlogMs: Double { Double(source.availableFrames) / source.sampleRate * 1000 }
}
