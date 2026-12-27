// Offline checks, no headphones needed. Arguments pick sections: ldac config avdtp stream control
import CLDACDecoder
import Foundation
import Synchronization

setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ ok: Bool, _ what: String) { print("\(ok ? "ok  " : "FAIL") \(what)"); if !ok { failures += 1 } }
/// Signal-to-noise of `x` against a sine of known frequency (least-squares fit of amplitude and phase).
func toneSNR(_ x: ArraySlice<Double>, hz: Double, rate: Double) -> Double {
    var cc = 0.0, ss = 0.0, cs = 0.0, xc = 0.0, xs = 0.0
    for (i, v) in x.enumerated() {
        let w = 2 * .pi * hz * Double(i) / rate, c = cos(w), s = sin(w)
        cc += c * c; ss += s * s; cs += c * s; xc += v * c; xs += v * s
    }
    let det = cc * ss - cs * cs, a = (xc * ss - xs * cs) / det, b = (xs * cc - xc * cs) / det
    var sig = 0.0, noise = 0.0
    for (i, v) in x.enumerated() {
        let w = 2 * .pi * hz * Double(i) / rate, m = a * cos(w) + b * sin(w)
        sig += m * m; noise += (v - m) * (v - m)
    }
    return 10 * log10(sig / max(noise, 1e-30))
}

func ldac() {
    for rate in [44100, 48000, 96000] {
        for level in 0..<5 {
            let e = LDACPacketEncoder(sampleRate: rate, mtu: 679)!
            e.level = level
            var left: [Double] = [], right: [Double] = [], total = 0, tooBig = 0, bad = 0, seqOK = true, lastSeq = -1
            let dec = ccdec_new()
            var pcm = [Float](repeating: 0, count: 256), packet = [UInt8](repeating: 0, count: maxPacketBytes)
            let blocks = rate * 2 / 128
            for b in 0..<blocks {
                for i in 0..<128 {
                    let t = Double(b * 128 + i) / Double(rate)
                    pcm[i * 2] = Float(0.5 * sin(2 * .pi * 1000 * t)); pcm[i * 2 + 1] = Float(0.5 * sin(2 * .pi * 3000 * t))
                }
                guard let n = e.encode(pcm, into: &packet) else { bad += 1; continue }
                if n == 0 { continue }
                total += n
                if n > 679 { tooBig += 1 }
                let seq = Int(packet[2]) << 8 | Int(packet[3])
                if seq != lastSeq + 1 { seqOK = false }
                lastSeq = seq
                var at = 13
                for _ in 0..<Int(packet[12]) {
                    var out = [Int16](repeating: 0, count: 1024), used: Int32 = 0
                    let got = packet.withUnsafeBufferPointer { ccdec_decode(dec, $0.baseAddress! + at, Int32(n - at), &out, &used) }
                    if got <= 0 { bad += 1; break }
                    for i in 0..<Int(got) { left.append(Double(out[i * 2]) / 32768); right.append(Double(out[i * 2 + 1]) / 32768) }
                    at += Int(used)
                }
                if at != n { bad += 1 }
            }
            let mid = left.count / 4..<max(left.count * 3 / 4, left.count / 4 + 1)
            let l = toneSNR(left[mid], hz: 1000, rate: Double(rate)), r = toneSNR(right[mid], hz: 3000, rate: Double(rate))
            let kbps = Double(total) * 8 / 2 / 1000
            check(bad == 0 && tooBig == 0 && seqOK && l > 45 && r > 45 && abs(kbps - Double(e.ladder[level])) < Double(e.ladder[level]) * 0.08,
                  String(format: "LDAC %d Hz %d kbps: decodes, SNR L %.0f dB R %.0f dB, measured %.0f kbps with headers", rate, e.ladder[level], l, r, kbps))
        }
    }
}

func config() {
    let ldacCap: [UInt8] = [0, 0xFF, 0x2D, 1, 0, 0, 0xAA, 0, 0x3C, 7]
    check(StreamConfig.choose(from: ldacCap, preferredRate: 48000)?.element == [0, 0xFF, 0x2D, 1, 0, 0, 0xAA, 0, 0x10, 1], "LDAC 48 kHz stereo element")
    check(StreamConfig.choose(from: ldacCap, preferredRate: 96000)?.sampleRate == 96000, "LDAC 96 kHz when asked")
    check(StreamConfig.choose(from: [0, 2, 0x80, 1, 4, 0, 0, 0], preferredRate: 48000) == nil, "AAC is not picked")
}

func avdtp() {
    var sv: [Int32] = [0, 0]
    socketpair(AF_UNIX, SOCK_STREAM, 0, &sv)
    let far = sv[1]
    Thread.detachNewThread {     // simulated headphones
        var b = [UInt8](repeating: 0, count: 512)
        while case let n = read(far, &b, 512), n > 0 {
            let label = b[0] & 0xF0
            var out: [UInt8]
            switch b[1] {
            case 1: out = [label | 2, 1, 1 << 2, 8, 2 << 2 | 2, 8]
            case 12: out = [label | 3, 12, 0x19]        // older headphones: no GET_ALL_CAPABILITIES
            case 2: out = [label | 2, 2, 1, 0, 7, 10, 0, 0xFF, 0x2D, 1, 0, 0, 0xAA, 0, 0x3C, 7, 8, 0]
            case 3: out = [label | 3, 3, 7, 0x29]
            case 6:
                var report: [UInt8] = [0x50, 13, 1 << 2, 0x07, 0xD0]
                _ = write(far, &report, 5); usleep(50000)
                out = [label | 2, 6]
            default: continue
            }
            _ = write(far, &out, out.count)
        }
    }
    let s = Signaling(fd: sv[0])
    let eps = try? s.discover(timeout: 1)
    check(eps?.count == 2 && eps?[0].isAudioSink == true && eps?[1].inUse == true, "DISCOVER")
    let caps = try? s.capabilities(1)
    check(caps?.contains { $0.category == Capability.codec && Codec.identify($0.value) == .ldac } == true, "capabilities, with fallback to the older request")
    do { try s.send(.setConfiguration); check(false, "refusal") } catch AVDTPError.rejected(_, let p) { check(p == [7, 0x29], "refusal is reported with its code") } catch { check(false, "refusal: \(error)") }
    check((try? s.send(.open)) != nil && s.delayMs == 200, "headphones' delay report (200 ms) handled mid-request")
    do { try s.send(.start, timeout: 0.3); check(false, "timeout") } catch AVDTPError.timeout { check(true, "missing answer times out") } catch { check(false, "timeout: \(error)") }
    close(far); usleep(200000)
    check(s.isClosed, "disconnect noticed")
}

/// Produces a tone in real time, 256 frames at a time like the audio system.
final class FakeSource: AudioSource, @unchecked Sendable {
    let sampleRate: Double, t0 = DispatchTime.now().uptimeNanoseconds
    var taken = 0
    init(_ r: Double) { sampleRate = r }
    var availableFrames: Int { Int(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9 * sampleRate) / 256 * 256 - taken }
    func read(_ out: UnsafeMutablePointer<Float>, frames: Int) -> Bool {
        guard availableFrames >= frames else { return false }
        for i in 0..<frames { let v = Float(0.5 * sin(2 * .pi * 1000 * Double(taken + i) / sampleRate)); out[i * 2] = v; out[i * 2 + 1] = v }
        taken += frames
        return true
    }
    func drop(_ f: Int) { taken += min(f, availableFrames) }
    var gain: Float { 1 }
    var isStale: Bool { false }
    func stop() {}
}

/// Streams through a socket pair whose reader plays bluetoothd: one read, one Bluetooth packet.
func streamRun(_ name: String, codec: StreamConfig, sourceRate: Double, seconds: Double, stallAt: Double? = nil) {
    var sv: [Int32] = [0, 0]
    socketpair(AF_UNIX, SOCK_STREAM, 0, &sv)
    let mtu = 895, enc = makeEncoder(codec, mtu: mtu)!
    let s = try! Streamer(fd: sv[0], mtu: mtu, encoder: enc, rate: Double(codec.sampleRate), fixedKbps: nil) { FakeSource(sourceRate) }
    s.userLevel = 1
    let packets = Atomic<Int>(0), broken = Atomic<Int>(0), far = sv[1]
    let t0 = Date()
    Thread.detachNewThread {
        var b = [UInt8](repeating: 0, count: 895), last = -1, stalled = false
        while case let n = read(far, &b, 895), n > 0 {
            let seq = Int(b[2]) << 8 | Int(b[3])
            if b[0] != 0x80 || b[1] != 0x60 || seq != last + 1 { broken.add(1, ordering: .relaxed) }
            last = seq
            packets.add(1, ordering: .relaxed)
            if let stallAt, !stalled, Date().timeIntervalSince(t0) > stallAt { stalled = true; usleep(180_000) }
        }
    }
    s.start()
    var low = Int.max
    while Date().timeIntervalSince(t0) < seconds { usleep(100_000); if s.stats.kbps > 0 { low = min(low, s.stats.kbps) } }
    let st = s.stats
    if stallAt == nil {
        s.stop()
        check(broken.load(ordering: .relaxed) == 0 && packets.load(ordering: .relaxed) > 50 && st.drops == 0 && st.backlogMs < 40 && st.peak > 0.45 && s.end == .stopped,
              String(format: "%@: %d packets, all intact, %.0f kbps sent, at most %.0f ms behind", name, packets.load(ordering: .relaxed), st.sentKbps, st.backlogMs))
    } else {
        check(broken.load(ordering: .relaxed) == 0 && low < enc.ladder[3] && s.end == nil, "\(name): bitrate stepped down to \(low) kbps after a 180 ms stall and kept playing")
        close(far); usleep(400_000)
        check(s.end == .linkClosed, "\(name): a closed link ends the stream")
        s.stop()
    }
    close(sv[0])
}

func control() {
    var c = BitrateControl(start: 3, top: 4), t = 0.0
    while c.level < 4, t < 60 { _ = c.update(backlogMs: 5, dt: 0.02); t += 0.02 }
    check(c.level == 4 && t < 10, String(format: "bitrate climbs on a quiet link after %.0f s", t))
    _ = c.update(backlogMs: 90, dt: 0.02)
    check(c.level == 3, "and steps down at once when behind")
    t = 0
    while c.level < 4, t < 60 { _ = c.update(backlogMs: 5, dt: 0.02); t += 0.02 }
    check(t > 12, String(format: "then waits longer before retrying (%.0f s)", t))
}

func settings() {
    // Recorded from a WF-1000XM6 (xmbuds, by way of xmctl): Ambient Sound, automatic, level 20.
    let xm6: [UInt8] = [0x67, 0x19, 1, 1, 1, 0, 0x14, 1, 0]
    var s = HeadphoneState()
    check(Sony.apply(xm6, to: &s) && s.mode == .ambient && s.ambientLevel == 20 && s.autoAmbient == true, "Sony: reads a recorded WF-1000XM6 noise setting")
    var n = SonyNoise(xm6)!
    n.mode = .cancelling
    check(n.write == [0x68, 0x19, 1, 1, 0, 0, 0x14, 1, 0], "Sony: noise canceling keeps the other settings")
    n.mode = .off
    check(n.write == [0x68, 0x19, 1, 0, 0, 0, 0x14, 1, 0], "Sony: off keeps the other settings")
    check(SonyNoise(Array(xm6.dropLast())) == nil, "Sony: a cut-off record is refused")
    Sony.apply([0x23, 0x0A, 55, 0, 30], to: &s); Sony.apply([0x25, 0x09, 80, 0, 75, 1, 30, 30], to: &s)
    check(s.batteries.map(\.percent) == [80, 75, 55] && s.batteries[1].charging, "Sony: left, right and case battery")
    check(Sony.apply([0x13, 0x02, 0x10], to: &s) && s.codec == "LDAC", "Sony: codec in use")
    check(SonyFrame.encode(0x0C, 0, [0x00, 0x00]) == [0x3E, 0x0C, 0, 0, 0, 0, 2, 0, 0, 0x0E, 0x3C], "Sony: frame bytes")
    var d = SonyDecoder(), got: [SonyDecoder.Frame] = []
    let odd: [UInt8] = [0x3C, 0x3D, 0x3E, 7], frame = SonyFrame.encode(0x0C, 1, odd)
    var bad = frame; bad[8] ^= 1
    for b in [9, 9] + frame + bad + frame { got += d.feed([b]) }
    check(got == [.init(kind: 0x0C, seq: 1, payload: odd), .init(kind: 0x0C, seq: 1, payload: odd)], "Sony: byte by byte, with escapes, skipping a damaged frame")

    var h = HeadphoneState(), buf: [UInt8] = [2, 2, 3, 4, 90, 255, 255, 0, 31, 3, 3, 1, 1, 31, 3]
    for p in Bose.decode(&buf) { Bose.apply(p, to: &h) }
    check(h.batteries.map(\.percent) == [90] && h.mode == .aware && buf == [31, 3], "Bose: battery and mode, keeping half a packet")
    Bose.apply(.init(block: 2, function: 2, op: 3, payload: [60, 255, 255, 1, 61, 255, 255, 2, 80, 255, 255, 3, 60, 255, 255, 4]), to: &h)
    check(h.batteries.map(\.part) == [.left, .right, .chargingCase] && h.batteries.map(\.percent) == [61, 60, 80], "Bose: earbud batteries")
    check(Bose.encode(Bose.currentMode, Bose.start, [1, 0]) == [31, 3, 5, 2, 1, 0], "Bose: mode switch bytes")
}

let ldac48 = StreamConfig(codec: .ldac, sampleRate: 48000, element: []), ldac96 = StreamConfig(codec: .ldac, sampleRate: 96000, element: [])
let sections: [(String, () -> Void)] = [
    ("ldac", ldac), ("config", config), ("avdtp", avdtp), ("control", control), ("settings", settings),
    ("stream-ldac", { streamRun("LDAC stream", codec: ldac48, sourceRate: 48000, seconds: 14) }),
    ("stream-resample", { streamRun("LDAC 96 kHz from 48 kHz audio", codec: ldac96, sourceRate: 48000, seconds: 8) }),
    ("stream-44k", { streamRun("LDAC 48 kHz from 44.1 kHz audio", codec: ldac48, sourceRate: 44100, seconds: 8) }),
    ("stream-stall", { streamRun("LDAC on a bad link", codec: ldac48, sourceRate: 48000, seconds: 7, stallAt: 4) }),
]
let args = CommandLine.arguments.dropFirst()
for (name, run) in sections where args.isEmpty || args.contains(name) { run() }
exit(failures == 0 ? 0 : 1)
