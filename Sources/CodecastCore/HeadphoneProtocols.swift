import Foundation

// Message formats of the headphones' settings channels. Pure encoding and decoding, no I/O.
// Sony: after xmctl (MIT). Bose: after bosectl (MIT). See Licenses/.

public struct BatteryLevel: Equatable, Sendable, Identifiable {
    public enum Part: String, Sendable { case both = "Battery", left = "Left", right = "Right", chargingCase = "Case" }
    public var part: Part, percent: Int, charging: Bool
    public var id: Part { part }
}

public enum NoiseMode: String, CaseIterable, Sendable, Identifiable {
    case cancelling = "Noise Canceling", ambient = "Ambient Sound", off = "Off"      // Sony
    case quiet = "Quiet", aware = "Aware", immersion = "Immersion", cinema = "Cinema"  // Bose
    public var id: String { rawValue }
    static let sony: [NoiseMode] = [.cancelling, .ambient, .off], bose: [NoiseMode] = [.quiet, .aware, .immersion, .cinema]
}

public struct HeadphoneState: Equatable, Sendable {
    public var batteries: [BatteryLevel] = []
    public var modes: [NoiseMode] = []          // what these headphones can switch to
    public var mode: NoiseMode?
    public var ambientLevel: Int?, ambientRange = 1...20
    public var autoAmbient: Bool?, focusOnVoice: Bool?
    public var codec: String?                   // as the headphones report it
}

// MARK: - Sony

enum SonyFrame {
    static let ack: UInt8 = 0x01, table1: UInt8 = 0x0C
    static func needsAck(_ kind: UInt8) -> Bool { [0x0C, 0x0D, 0x0E, 0x2C].contains(kind) }

    static func encode(_ kind: UInt8, _ seq: UInt8, _ payload: [UInt8]) -> [UInt8] {
        let n = UInt32(payload.count)
        var body = [kind, seq, UInt8(n >> 24 & 255), UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255)] + payload
        body.append(body.reduce(0, &+))
        return [0x3E] + body.flatMap { [0x3C, 0x3D, 0x3E].contains($0) ? [0x3D, $0 & 0xEF] : [$0] } + [0x3C]
    }
}

struct SonyDecoder {
    struct Frame: Equatable { var kind: UInt8, seq: UInt8, payload: [UInt8] }
    private var body: [UInt8]?, escaped = false

    /// Damaged frames are skipped; the headphones send them again when they get no ACK.
    mutating func feed(_ bytes: some Sequence<UInt8>) -> [Frame] {
        var out: [Frame] = []
        for b in bytes {
            switch b {
            case 0x3E: body = []; escaped = false
            case 0x3C:
                if let f = body, !escaped, f.count >= 7, f.dropLast().reduce(0, &+) == f.last!,
                   f[2..<6].reduce(0, { $0 << 8 | Int($1) }) == f.count - 7 {
                    out.append(Frame(kind: f[0], seq: f[1], payload: Array(f[6..<(f.count - 1)])))
                }
                body = nil
            case 0x3D: escaped = true
            default:
                body?.append(escaped ? b | 0x10 : b)
                escaped = false
                if (body?.count ?? 0) > 4096 { body = nil }
            }
        }
        return out
    }
}

/// The whole noise control record. A write replaces all of it, so it always starts from the last one read.
struct SonyNoise: Equatable {
    var type: UInt8                 // 0x17: WF-1000XM5; 0x19: WF-1000XM6, adds automatic ambient sound
    var on: Bool, ambient: Bool, voice: Bool, level: UInt8
    var auto = false, sensitivity: UInt8 = 0

    init?(_ p: [UInt8]) {
        guard p.count >= 7, p[1] == 0x17 && p.count == 7 || p[1] == 0x19 && p.count == 9, p[3...5].allSatisfy({ $0 <= 1 }) else { return nil }
        type = p[1]; on = p[3] == 1; ambient = p[4] == 1; voice = p[5] == 1; level = p[6]
        if type == 0x19 {
            guard p[7] <= 1, p[8] <= 2 else { return nil }
            auto = p[7] == 1; sensitivity = p[8]
        }
    }
    var write: [UInt8] {
        [0x68, type, 1, on ? 1 : 0, ambient ? 1 : 0, voice ? 1 : 0, level] + (type == 0x19 ? [auto ? 1 : 0, sensitivity] : [])
    }
    var mode: NoiseMode {
        get { !on ? .off : ambient ? .ambient : .cancelling }
        set { on = newValue != .off; ambient = newValue == .ambient }
    }
}

enum Sony {
    /// Function numbers from the headphones' own list.
    static func functions(_ p: [UInt8]) -> Set<UInt8>? {
        guard p.count >= 3, p[0] == 0x07, p[1] == 0, p.count >= 3 + 2 * Int(p[2]) else { return nil }
        return Set(stride(from: 3, to: 3 + 2 * Int(p[2]), by: 2).map { p[$0] })
    }

    /// Applies an answer or a notification. False when it holds nothing we show.
    @discardableResult static func apply(_ p: [UInt8], to s: inout HeadphoneState) -> Bool {
        guard p.count >= 3 else { return false }
        func level(_ part: BatteryLevel.Part, _ i: Int) -> BatteryLevel { .init(part: part, percent: min(100, Int(p[i])), charging: p[i + 1] == 1) }
        switch (p[0], p[1]) {
        case (0x23, 0x01), (0x23, 0x09), (0x25, 0x01), (0x25, 0x09):
            guard p.count >= 6 else { return false }
            s.batteries = [level(.left, 2), level(.right, 4)] + s.batteries.filter { $0.part == .chargingCase }
        case (0x23, 0x02), (0x23, 0x0A), (0x25, 0x02), (0x25, 0x0A):
            guard p.count >= 4 else { return false }
            s.batteries = s.batteries.filter { $0.part != .chargingCase } + [level(.chargingCase, 2)]
        case (0x13, 0x02), (0x15, 0x02):
            s.codec = [0x01: "SBC", 0x02: "AAC", 0x10: "LDAC", 0x20: "aptX", 0x21: "aptX HD", 0x30: "LC3"][p[2]]
        case (0x61, 0x17), (0x61, 0x19):
            guard p.count >= 7, p[4] <= p[5], p[5] > 0, p[5] <= 100 else { return false }
            s.ambientRange = Int(max(1, p[4]))...Int(max(1, p[5]))
        case (0x67, _), (0x69, _):
            guard let n = SonyNoise(p) else { return false }
            s.modes = NoiseMode.sony; s.mode = n.mode; s.ambientLevel = Int(n.level); s.focusOnVoice = n.voice
            s.autoAmbient = n.type == 0x19 ? n.auto : nil
        default: return false
        }
        return true
    }
}

// MARK: - Bose

enum Bose {
    struct Packet: Equatable { var block: UInt8, function: UInt8, op: UInt8, payload: [UInt8] }
    static let get: UInt8 = 1, start: UInt8 = 5, error: UInt8 = 4
    static let battery: (UInt8, UInt8) = (2, 2), currentMode: (UInt8, UInt8) = (31, 3)

    static func encode(_ a: (UInt8, UInt8), _ op: UInt8, _ payload: [UInt8] = []) -> [UInt8] { [a.0, a.1, op, UInt8(payload.count)] + payload }

    /// Takes whole packets off the front of `buffer`.
    static func decode(_ buffer: inout [UInt8]) -> [Packet] {
        var out: [Packet] = [], at = 0
        while buffer.count - at >= 4, buffer.count - at >= 4 + Int(buffer[at + 3]) {
            let n = Int(buffer[at + 3])
            out.append(Packet(block: buffer[at], function: buffer[at + 1], op: buffer[at + 2] & 15, payload: Array(buffer[(at + 4)..<(at + 4 + n)])))
            at += 4 + n
        }
        buffer.removeFirst(at)
        return out
    }

    @discardableResult static func apply(_ p: Packet, to s: inout HeadphoneState) -> Bool {
        guard p.op == 3 || p.op == 6, let first = p.payload.first else { return false }
        switch (p.block, p.function) {
        case (2, 2):
            // Earbuds send four-byte records [level, -, -, part]; headphones one level first.
            let parts: [UInt8: BatteryLevel.Part] = [1: .right, 2: .left, 3: .chargingCase]
            if p.payload.count >= 8, p.payload.count % 4 == 0 {
                let all = stride(from: 0, to: p.payload.count, by: 4).compactMap { i in
                    parts[p.payload[i + 3]].flatMap { p.payload[i] <= 100 ? BatteryLevel(part: $0, percent: Int(p.payload[i]), charging: false) : nil }
                }
                s.batteries = [.left, .right, .chargingCase].compactMap { part in all.first { $0.part == part } }
            } else if first <= 100 { s.batteries = [.init(part: .both, percent: Int(first), charging: false)] }
        case (31, 3):
            s.modes = NoiseMode.bose
            s.mode = Int(first) < NoiseMode.bose.count ? NoiseMode.bose[Int(first)] : nil    // nil: one of the user's own modes
        default: return false
        }
        return true
    }
}
