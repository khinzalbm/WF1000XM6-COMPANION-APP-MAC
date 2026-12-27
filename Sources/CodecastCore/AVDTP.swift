import Foundation

public enum Signal: UInt8, Sendable {
    case discover = 1, getCapabilities, setConfiguration, getConfiguration, reconfigure, open, start,
         close, suspend, abort, securityControl, getAllCapabilities, delayReport
}

public enum AVDTPError: Error, CustomStringConvertible {
    case closed, timeout(Signal), rejected(Signal, [UInt8])
    public var description: String {
        switch self {
        case .closed: "the headphones closed the connection"
        case .timeout(let s): "no answer to \(s)"
        case .rejected(let s, let p): "\(s) refused [\(p.map { String(format: "%02x", $0) }.joined(separator: " "))]"
        }
    }
}

public struct Capability: Equatable {
    public var category: UInt8
    public var value: [UInt8]
    public static let transport: UInt8 = 1, codec: UInt8 = 7, delayReporting: UInt8 = 8
    public init(_ category: UInt8, _ value: [UInt8] = []) { self.category = category; self.value = value }

    public static func parse(_ b: [UInt8]) -> [Capability] {
        var out: [Capability] = [], i = 0
        while i + 1 < b.count, i + 2 + Int(b[i + 1]) <= b.count {
            let n = Int(b[i + 1])
            out.append(Capability(b[i], Array(b[(i + 2)..<(i + 2 + n)])))
            i += 2 + n
        }
        return out
    }
    public static func encode(_ caps: [Capability]) -> [UInt8] { caps.flatMap { [$0.category, UInt8($0.value.count)] + $0.value } }
}

/// AVDTP signaling on a blocking socket: requests from the session thread, replies and the
/// headphones' own commands handled on a reader thread.
public final class Signaling: @unchecked Sendable {
    private let fd: Int32
    private let cond = NSCondition()
    private var label: UInt8 = 0
    private var reply: (label: UInt8, type: UInt8, payload: [UInt8])?
    private var closed = false
    public private(set) var delayMs: Double?
    public private(set) var sinkEnded = false
    private var suspendedBySink = false

    public init(fd: Int32) {
        self.fd = fd
        Thread.detachNewThread { [self] in readLoop() }
    }

    public var isClosed: Bool { cond.withLock { closed } }
    /// True once after the headphones suspended the stream themselves.
    public func takeSinkSuspend() -> Bool { cond.withLock { defer { suspendedBySink = false }; return suspendedBySink } }

    private func readLoop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN {
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                poll(&p, 1, 500)
                continue
            }
            if n <= 0 { cond.withLock { closed = true; cond.broadcast() }; return }
            guard n >= 2, (buf[0] >> 2) & 3 == 0 else { Log.write("avdtp: unhandled packet of \(n) bytes"); continue }
            let type = buf[0] & 3, payload = Array(buf[2..<n])
            if type == 0 { answer(label: buf[0] >> 4, id: buf[1] & 0x3f, payload) }
            else { cond.withLock { reply = (buf[0] >> 4, type, payload); cond.broadcast() } }
        }
    }

    private func answer(label: UInt8, id: UInt8, _ payload: [UInt8]) {
        let signal = Signal(rawValue: id)
        var out: [UInt8]
        switch signal {
        case .delayReport, .suspend, .start, .close, .abort: out = [label << 4 | 2, id]
        default: out = [label << 4 | 3, id, 0x19]       // we offer no endpoints: not supported
        }
        _ = write(fd, &out, out.count)
        Log.write("avdtp: headphones sent \(signal.map { "\($0)" } ?? "\(id)")")
        cond.withLock {
            if signal == .delayReport, payload.count >= 3 { delayMs = Double(Int(payload[1]) << 8 | Int(payload[2])) / 10 }
            if signal == .close || signal == .abort { sinkEnded = true }
            if signal == .suspend { suspendedBySink = true }
        }
    }

    @discardableResult
    public func send(_ signal: Signal, _ payload: [UInt8] = [], timeout: Double = 3) throws -> [UInt8] {
        cond.lock(); defer { cond.unlock() }
        guard !closed else { throw AVDTPError.closed }
        label = (label + 1) & 15
        reply = nil
        var out = [label << 4, signal.rawValue] + payload
        guard write(fd, &out, out.count) == out.count else { throw AVDTPError.closed }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let r = reply, r.label == label {
                guard r.type == 2 else { throw AVDTPError.rejected(signal, r.payload) }
                return r.payload
            }
            if closed { throw AVDTPError.closed }
            if !cond.wait(until: deadline) { throw AVDTPError.timeout(signal) }
        }
    }

    public struct Endpoint { public var seid: UInt8, inUse: Bool, isAudioSink: Bool }

    public func discover(timeout: Double) throws -> [Endpoint] {
        let p = try send(.discover, timeout: timeout)
        return stride(from: 0, to: p.count - 1, by: 2).map {
            Endpoint(seid: p[$0] >> 2, inUse: p[$0] >> 1 & 1 == 1, isAudioSink: p[$0 + 1] >> 4 == 0 && p[$0 + 1] >> 3 & 1 == 1)
        }
    }

    public func capabilities(_ seid: UInt8) throws -> [Capability] {
        do { return Capability.parse(try send(.getAllCapabilities, [seid << 2])) }
        catch AVDTPError.rejected { return Capability.parse(try send(.getCapabilities, [seid << 2])) }
    }
}
