import CodecastBT
import Foundation

/// The settings channel of one pair of headphones: battery, noise control, codec in use.
/// Works on its own thread; `onChange` is called from there, with nil once the channel is closed.
public final class HeadphoneControl: @unchecked Sendable {
    public enum Change: Equatable, Sendable { case mode(NoiseMode), ambientLevel(Int), autoAmbient(Bool), focusOnVoice(Bool) }

    private let address: String
    private let onChange: @Sendable (HeadphoneState?, _ note: String?) -> Void
    private let lock = NSCondition()
    private var queue: [Change] = [], closing = false, finished = false
    // Control thread only from here on.
    private var channel: CodecastChannel?
    private var state = HeadphoneState()
    private var decoder = SonyDecoder(), seq: UInt8 = 0, lastIn: UInt8?, noise: SonyNoise?
    private var boseBuffer: [UInt8] = []

    public init(address: String, onChange: @escaping @Sendable (HeadphoneState?, String?) -> Void) {
        self.address = address; self.onChange = onChange
        Thread.detachNewThread { [self] in run() }
    }

    public func send(_ c: Change) {
        lock.withLock {
            // Only the newest position of a slider matters.
            if case .ambientLevel = c { queue.removeAll { if case .ambientLevel = $0 { true } else { false } } }
            queue.append(c)
        }
    }

    /// Returns once the channel is closed, or after `wait` seconds. Any thread.
    public func close(wait: Double = 0) {
        lock.lock(); defer { lock.unlock() }
        closing = true
        let until = Date().addingTimeInterval(wait)
        while wait > 0, !finished, lock.wait(until: until) {}
    }
    private var isClosing: Bool { lock.withLock { closing } }

    private struct Problem: Error, CustomStringConvertible { var description: String }

    private func run() {
        var note: String?
        do { try work() } catch { if !isClosing { note = "\(error)"; Log.write("control: \(error)") } }
        channel?.close(); channel = nil
        lock.withLock { finished = true; lock.broadcast() }
        onChange(nil, note)
    }

    private func work() throws {
        var kind: Int32 = 0, code: Int32 = 0
        guard let ch = CCOpenControl(address, 4, &kind, &code) else {
            throw Problem(description: code == -30 ? "These headphones have no settings channel Codecast knows"
                          : "The headphones' settings channel did not open; another app or phone may be using it (code \(code))")
        }
        channel = ch
        if isClosing { return }
        if kind == 1 { try sonyStart() } else { try boseRefresh() }
        Log.write("control: \(kind == 1 ? "Sony" : "Bose"), battery \(state.batteries.map { "\($0.part.rawValue) \($0.percent)%" }.joined(separator: ", ")), mode \(state.mode?.rawValue ?? "unknown"), codec \(state.codec ?? "not reported")")
        onChange(state, nil)
        var refreshed = Date()
        while !isClosing {
            if let c = lock.withLock({ queue.isEmpty ? nil : queue.removeFirst() }) {
                let note = try kind == 1 ? sonySet(c) : boseSet(c)
                Log.write("control: \(c) -> \(note ?? "done")")
                onChange(state, note)
                continue
            }
            let before = state
            if kind == 1 { for f in try sonyRead(0.1) { Sony.apply(f, to: &state); remember(f) } }
            else { for p in try boseRead(0.1) { Bose.apply(p, to: &state) } }
            if Date().timeIntervalSince(refreshed) > 60 {
                refreshed = Date()
                if kind == 1 { try sonyRefresh() } else { try boseRefresh() }
            }
            if state != before { onChange(state, nil) }
        }
    }

    // MARK: Bytes

    private func write(_ bytes: [UInt8]) throws {
        var done = 0
        while done < bytes.count {
            let n = bytes.withUnsafeBytes { Darwin.write(channel!.fd, $0.baseAddress! + done, bytes.count - done) }
            if n > 0 { done += n; continue }
            guard n < 0, errno == EAGAIN || errno == EINTR else { throw Problem(description: "The settings channel closed") }
            var p = pollfd(fd: channel!.fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&p, 1, 1000) > 0 else { throw Problem(description: "The settings channel is stuck") }
        }
    }
    private func read(_ seconds: Double) throws -> [UInt8] {
        var p = pollfd(fd: channel!.fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, Int32(max(0, seconds) * 1000)) > 0 else { return [] }
        var b = [UInt8](repeating: 0, count: 2048)
        let n = Darwin.read(channel!.fd, &b, b.count)
        if n > 0 { return Array(b[..<n]) }
        if n < 0, errno == EAGAIN || errno == EINTR { return [] }
        throw Problem(description: "The settings channel closed")
    }

    // MARK: Sony

    private var acked: UInt8?
    /// New table 1 messages. Every message is acknowledged; one sent twice is returned once.
    private func sonyRead(_ seconds: Double) throws -> [[UInt8]] {
        var out: [[UInt8]] = []
        for f in decoder.feed(try read(seconds)) {
            if f.kind == SonyFrame.ack { acked = f.seq; continue }
            guard SonyFrame.needsAck(f.kind) else { continue }
            try write(SonyFrame.encode(SonyFrame.ack, 1 - (f.seq & 1), []))
            let again = lastIn == f.seq && f.payload.first != 0x01
            lastIn = f.seq
            if !again, f.kind == SonyFrame.table1 { out.append(f.payload) }
        }
        return out
    }

    /// Sends one message and waits for its ACK and, with `answer`, the reply starting with those bytes.
    @discardableResult private func ask(_ payload: [UInt8], _ answer: [UInt8]? = nil) throws -> [UInt8]? {
        let frame = SonyFrame.encode(SonyFrame.table1, seq, payload)
        acked = nil
        try write(frame)
        var got = false, reply: [UInt8]?, sends = 1, until = Date().addingTimeInterval(0.75)
        while !isClosing {
            for p in try sonyRead(min(0.1, max(0, until.timeIntervalSinceNow))) {
                Sony.apply(p, to: &state); remember(p)
                if let answer, p.starts(with: answer) { reply = p }
            }
            if !got, acked == 1 - seq { got = true; seq = 1 - seq; until = Date().addingTimeInterval(1.5) }
            if got, answer == nil || reply != nil { return reply }
            guard until.timeIntervalSinceNow <= 0 else { continue }
            if got { return nil }               // acknowledged only: not supported
            guard sends < 5 else { throw Problem(description: "The headphones' settings channel does not answer; another app or phone may be using it") }
            sends += 1; until = Date().addingTimeInterval(0.75)
            try write(frame)
        }
        return nil
    }
    private func remember(_ p: [UInt8]) {
        if p.first == 0x67 || p.first == 0x69, let n = SonyNoise(p), n.type == noiseType { noise = n }
    }

    private var noiseType: UInt8 = 0x17, buds: UInt8 = 0x01, cradle: UInt8 = 0x0A
    private func sonyStart() throws {
        guard try ask([0x00, 0x00], [0x01]) != nil else { throw Problem(description: "The headphones did not report their settings version") }
        if let f = try ask([0x06, 0x00], [0x07]).flatMap(Sony.functions) {
            noiseType = f.contains(0x6D) ? 0x19 : 0x17
            buds = f.contains(0x29) ? 0x09 : 0x01
            cradle = f.contains(0x22) && !f.contains(0x2A) ? 0x02 : 0x0A
        }
        try ask([0x60, noiseType], [0x61, noiseType])
        try sonyRefresh()
    }
    private func sonyRefresh() throws {
        try ask([0x22, buds], [0x23, buds])
        try ask([0x22, cradle], [0x23, cradle])
        try ask([0x12, 0x02], [0x13, 0x02])
        try ask([0x66, noiseType], [0x67, noiseType])
    }

    /// Returns what to tell the user when the headphones did not take the change.
    private func sonySet(_ c: Change) throws -> String? {
        try ask([0x66, noiseType], [0x67, noiseType])
        guard var n = noise else { return "The headphones did not report their noise control settings" }
        switch c {
        case .mode(let m): n.mode = m
        case .ambientLevel(let v): n.level = UInt8(clamping: v); n.auto = false     // a fixed level and automatic exclude each other
        case .autoAmbient(let v): n.auto = v
        case .focusOnVoice(let v): n.voice = v
        }
        if n == noise { return nil }
        try ask(n.write)
        for i in 0..<3 {
            if i > 0 { Thread.sleep(forTimeInterval: 0.4) }
            try ask([0x66, noiseType], [0x67, noiseType])
            if let now = noise, now.mode == n.mode, now.voice == n.voice, now.auto == n.auto, now.auto || now.level == n.level { return nil }
        }
        return "The headphones kept their setting. Are both earbuds in your ears?"
    }

    // MARK: Bose

    private func boseRead(_ seconds: Double) throws -> [Bose.Packet] {
        boseBuffer += try read(seconds)
        return Bose.decode(&boseBuffer)
    }
    @discardableResult private func boseAsk(_ a: (UInt8, UInt8), _ op: UInt8, _ payload: [UInt8] = []) throws -> Bose.Packet? {
        try write(Bose.encode(a, op, payload))
        let until = Date().addingTimeInterval(3)
        while !isClosing, until.timeIntervalSinceNow > 0 {
            var answer: Bose.Packet?
            for p in try boseRead(0.1) {
                Bose.apply(p, to: &state)
                if (p.block, p.function) == a, p.op != 7 { answer = p }
            }
            if let answer { return answer }
        }
        return nil
    }
    private func boseRefresh() throws {
        let b = try boseAsk(Bose.battery, Bose.get), m = try boseAsk(Bose.currentMode, Bose.get)
        if b == nil, m == nil, !isClosing { throw Problem(description: "The headphones' settings channel does not answer; another app or phone may be using it") }
    }
    private func boseSet(_ c: Change) throws -> String? {
        guard case .mode(let m) = c, let i = NoiseMode.bose.firstIndex(of: m) else { return nil }
        let r = try boseAsk(Bose.currentMode, Bose.start, [UInt8(i), 0])
        try boseAsk(Bose.currentMode, Bose.get)
        return state.mode == m ? nil : "The headphones kept their setting" + (r?.op == Bose.error ? " (error \(r!.payload.first ?? 0))" : "")
    }
}
