import Darwin
import Foundation
import Synchronization

/// Chooses the bitrate from how far sending has fallen behind. Down at once, up after a quiet
/// spell; a step up that fails is not tried again for longer and longer.
public struct BitrateControl {
    public private(set) var level: Int
    public let top: Int
    private var quiet = 0.0, hold = 8.0, sinceUp = 1e9, cooldown = 0.0

    public init(start: Int, top: Int) { level = min(start, top); self.top = top }

    public mutating func update(backlogMs: Double, dt: Double) -> Int {
        sinceUp += dt; cooldown -= dt
        if backlogMs > 70 {
            quiet = 0
            if cooldown <= 0, level > 0 {
                if sinceUp < 15 { hold = min(hold * 2, 120) }
                level -= backlogMs > 140 && level > 1 ? 2 : 1
                cooldown = 1.0
            }
        } else if backlogMs < 40 {
            quiet += dt
            if quiet >= hold, level < top { level += 1; quiet = 0; sinceUp = 0 }
            if sinceUp > 120 { hold = max(8, hold / 2); sinceUp = 15 }
        } else { quiet = 0 }
        return level
    }
}

public struct StreamStats: Sendable, Equatable {
    public var kbps = 0, sentKbps = 0.0, backlogMs = 0.0, drops = 0, seconds = 0.0, peak: Float = 0
}

/// Encodes and sends on a real-time thread until told to stop or the link fails.
public final class Streamer: @unchecked Sendable {
    public enum End: Equatable, Sendable { case stopped, linkClosed, stalled, encoderFailed, captureFailed }
    private let fd: Int32
    private let encoder: PacketEncoder, rate: Double
    private let makeSource: () throws -> AudioSource
    private var source: AudioSource
    private let stopFlag = Atomic<Bool>(false)
    private let done = DispatchSemaphore(value: 0)
    private let levelBits = Atomic<UInt32>(Float(0.25).bitPattern)
    private let fixedLevel: Int?
    private let lock = NSLock()
    private var _stats = StreamStats(), _end: End?

    public var stats: StreamStats { lock.withLock { _stats } }
    public var end: End? { lock.withLock { _end } }
    /// The app's own level, on top of the Mac's volume.
    public var userLevel: Float {
        get { Float(bitPattern: levelBits.load(ordering: .relaxed)) }
        set { levelBits.store(newValue.bitPattern, ordering: .relaxed) }
    }

    public init(fd: Int32, mtu: Int, encoder: PacketEncoder, rate: Double, fixedKbps: Int?, makeSource: @escaping () throws -> AudioSource) throws {
        self.fd = fd; self.encoder = encoder; self.rate = rate; self.makeSource = makeSource
        fixedLevel = fixedKbps.map { k in encoder.ladder.indices.min { abs(encoder.ladder[$0] - k) < abs(encoder.ladder[$1] - k) }! }
        source = try makeSource()
        // bluetoothd turns each read of this stream socket into one Bluetooth packet, so only one
        // packet may be inside at a time: "writable" must mean "empty".
        var size = Int32(mtu)
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, 4)
        setsockopt(fd, SOL_SOCKET, SO_SNDLOWAT, &size, 4)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    }

    public func start() {
        let t = Thread { [self] in
            let e = run()
            source.stop()
            lock.withLock { _end = e }
            Log.write("stream: ended (\(e))")
            done.signal()
        }
        t.name = "codecast.media"; t.qualityOfService = .userInteractive
        t.start()
    }
    public func stop() { stopFlag.store(true, ordering: .relaxed); _ = done.wait(timeout: .now() + 3); done.signal() }

    private func run() -> End {
        realtime()
        var adapter = RateAdapter(source, rate: rate)
        let block = encoder.blockFrames
        let pcm = UnsafeMutablePointer<Float>.allocate(capacity: block * 2)
        let packet = UnsafeMutablePointer<UInt8>.allocate(capacity: maxPacketBytes)
        defer { pcm.deallocate(); packet.deallocate() }
        var control = BitrateControl(start: min(encoder.level, encoder.ladder.count - 1), top: encoder.ladder.count - 1)
        if let fixedLevel { encoder.level = fixedLevel }
        let t0 = now()
        var gain: Float = 0, last = t0, lastSent = 0.0, window = t0, bytes = 0, worst = 0.0, peak: Float = 0, drops = 0

        while !stopFlag.load(ordering: .relaxed) {
            if source.isStale {
                source.stop()
                guard let next = try? makeSource() else { return .captureFailed }
                source = next; adapter = RateAdapter(next, rate: rate); gain = 0
            }
            var backlog = adapter.backlogMs
            if backlog > 250 {
                source.drop(Int((backlog - 40) / 1000 * source.sampleRate))
                if now() - t0 > 3 { drops += 1 }
                backlog = 250
            }
            let t = now()
            worst = max(worst, backlog)
            if fixedLevel == nil, t - last >= 0.02 {
                // The first seconds say nothing about the link: headphones start reading late.
                // Nor does an idle one: nothing is captured until something plays.
                if t - t0 > 3, backlog > 40 || t - lastSent < 0.5 {
                    let l = control.update(backlogMs: backlog, dt: t - last)
                    if l != encoder.level {
                        Log.write("stream: \(encoder.ladder[encoder.level]) -> \(encoder.ladder[l]) kbps, \(Int(backlog)) ms behind")
                        encoder.level = l
                    }
                }
                last = t
            }
            if t - window >= 1 {
                let s = StreamStats(kbps: encoder.ladder[encoder.level], sentKbps: Double(bytes) * 8 / (t - window) / 1000,
                                    backlogMs: worst, drops: drops, seconds: t - t0, peak: peak)
                lock.withLock { _stats = s }
                if Int(s.seconds) % 5 == 0 || worst > 70 {
                    Log.write(String(format: "stream: %.0f s, %d kbps, sent %.0f kbps, behind %.0f ms, drops %d, peak %.3f",
                                     s.seconds, s.kbps, s.sentKbps, worst, drops, peak))
                }
                window = t; bytes = 0; worst = 0; peak = 0
            }

            guard adapter.read(pcm, frames: block) else { usleep(1000); continue }
            let target = source.gain * userLevel, step = 1 / Float(rate * 0.4)      // 0.4 s full-scale ramp
            for f in 0..<block {
                gain += min(max(target - gain, -step), step)
                pcm[f * 2] *= gain; pcm[f * 2 + 1] *= gain
                peak = max(peak, abs(pcm[f * 2]), abs(pcm[f * 2 + 1]))
            }
            guard let n = encoder.encode(pcm, into: packet) else { return .encoderFailed }
            if n > 0 {
                if let e = send(packet, n) { return e }
                lastSent = now(); bytes += n
            }
        }
        return .stopped
    }

    private func send(_ p: UnsafePointer<UInt8>, _ n: Int) -> End? {
        let t0 = now()
        while !stopFlag.load(ordering: .relaxed) {
            var w = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let r = poll(&w, 1, 100)
            if r > 0 {
                if w.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { return .linkClosed }
                let sent = write(fd, p, n)
                if sent == n { return nil }
                if sent > 0 { Log.write("stream: partial write \(sent)/\(n)"); return .linkClosed }
                if errno != EAGAIN && errno != EINTR && errno != ENOBUFS { return .linkClosed }
                usleep(1000)
            }
            if now() - t0 > 8 { return .stalled }
        }
        return .stopped
    }

    private func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

    private func realtime() {
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        func ticks(_ ns: Double) -> UInt32 { UInt32(ns * Double(tb.denom) / Double(tb.numer)) }
        var policy = thread_time_constraint_policy_data_t(period: ticks(2_600_000), computation: ticks(500_000), constraint: ticks(2_000_000), preemptible: 1)
        let count = mach_msg_type_number_t(MemoryLayout.size(ofValue: policy) / 4)
        _ = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_policy_set(pthread_mach_thread_np(pthread_self()), UInt32(THREAD_TIME_CONSTRAINT_POLICY), $0, count)
            }
        }
    }
}
