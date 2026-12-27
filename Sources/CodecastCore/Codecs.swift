import Foundation
import CLDAC

public enum Codec: String, CaseIterable, Sendable, Identifiable {
    case ldac = "LDAC"
    public var id: String { rawValue }
    var vendor: UInt32 { 0x12D }
    var codecID: UInt16 { 0xAA }
    var elementLength: Int { 10 }

    public static func identify(_ v: [UInt8]) -> Codec? {
        guard v.count >= 8, v[1] == 0xFF else { return nil }
        let vendor = UInt32(v[2]) | UInt32(v[3]) << 8 | UInt32(v[4]) << 16 | UInt32(v[5]) << 24
        let id = UInt16(v[6]) | UInt16(v[7]) << 8
        return allCases.first { $0.vendor == vendor && $0.codecID == id && v.count >= $0.elementLength }
    }

    /// For the log: every codec the headphones list.
    public static func describe(_ v: [UInt8]) -> String {
        if let c = identify(v) { return c.rawValue }
        guard v.count >= 2 else { return "?" }
        switch v[1] {
        case 0: return "SBC"
        case 2: return "AAC"
        default: return "codec " + v.map { String(format: "%02x", $0) }.joined()
        }
    }
}

/// What was agreed with the headphones.
public struct StreamConfig: Equatable, Sendable {
    public var codec: Codec
    public var sampleRate: Int
    public var element: [UInt8]

    /// Picks a configuration from a capability element, or nil when nothing fits.
    public static func choose(from cap: [UInt8], preferredRate: Int) -> StreamConfig? {
        guard let codec = Codec.identify(cap) else { return nil }
        switch codec {
        case .ldac:
            guard cap[9] & 1 != 0 else { return nil }      // stereo
            let bits: [(Int, UInt8)] = [(48000, 0x10), (44100, 0x20), (96000, 0x04), (88200, 0x08)]
            let offered = bits.filter { cap[8] & $0.1 != 0 }
            guard let pick = offered.first(where: { $0.0 == preferredRate }) ?? offered.first else { return nil }
            return StreamConfig(codec: .ldac, sampleRate: pick.0, element: Array(cap[0..<8]) + [pick.1, 1])
        }
    }
}

/// Turns blocks of interleaved stereo Float32 into complete RTP packets.
public protocol PacketEncoder: AnyObject {
    var blockFrames: Int { get }
    /// Bitrates it can move between, lowest first.
    var ladder: [Int] { get }
    var level: Int { get set }
    /// Returns the packet's length, or 0 when no packet is complete yet; nil on an encoder error.
    func encode(_ pcm: UnsafePointer<Float>, into packet: UnsafeMutablePointer<UInt8>) -> Int?
}

public let maxPacketBytes = 1200

public func makeEncoder(_ c: StreamConfig, mtu: Int) -> PacketEncoder? {
    LDACPacketEncoder(sampleRate: c.sampleRate, mtu: mtu)
}

private func writeRTP(_ p: UnsafeMutablePointer<UInt8>, seq: UInt16, time: UInt32, ssrc: UInt32) {
    p[0] = 0x80; p[1] = 0x60
    p[2] = UInt8(seq >> 8); p[3] = UInt8(seq & 255)
    for i in 0..<4 {
        p[4 + i] = UInt8(truncatingIfNeeded: time >> UInt32(24 - 8 * i))
        p[8 + i] = UInt8(truncatingIfNeeded: ssrc >> UInt32(24 - 8 * i))
    }
}

public final class LDACPacketEncoder: PacketEncoder {
    public let blockFrames = 128
    public let ladder: [Int]
    private static let eqmid: [Int32] = [2, 4, 3, 1, 0]     // 330, 396, 492, 660, 990 kbps
    private let h: OpaquePointer
    private var current = 3
    private var seq: UInt16 = 0, time: UInt32 = 0, pending: UInt32 = 0
    private var scratch = [Float](repeating: 0, count: 256)

    public init?(sampleRate: Int, mtu: Int) {
        guard mtu >= 679, let h = ldacBT_get_handle() else { return nil }
        guard ldacBT_init_handle_encode(h, Int32(mtu), Self.eqmid[3], 1 /* stereo */, LDACBT_SMPL_FMT_F32, Int32(sampleRate)) == 0 else {
            ldacBT_free_handle(h); return nil
        }
        self.h = h
        let scale = sampleRate % 44100 == 0 ? 44100.0 / 48000.0 : 1
        ladder = [330, 396, 492, 660, 990].map { Int((Double($0) * scale).rounded()) }
    }
    deinit { ldacBT_free_handle(h) }

    public var level: Int {
        get { current }
        set {
            let target = min(max(newValue, 0), 4)
            while current != target {
                let up = target > current
                guard ldacBT_alter_eqmid_priority(h, up ? 1 : -1) == 0,
                      let now = Self.eqmid.firstIndex(of: ldacBT_get_eqmid(h)), now != current else { return }
                current = now
            }
        }
    }

    public func encode(_ pcm: UnsafePointer<Float>, into packet: UnsafeMutablePointer<UInt8>) -> Int? {
        for i in 0..<256 { scratch[i] = pcm[i] }
        var used: Int32 = 0, wrote: Int32 = 0, frames: Int32 = 0
        guard ldacBT_encode(h, &scratch, &used, packet + 13, &wrote, &frames) == 0 else { return nil }
        pending += 128
        guard wrote > 0 else { return 0 }
        writeRTP(packet, seq: seq, time: time, ssrc: 1)
        packet[12] = UInt8(frames & 15)
        seq &+= 1; time &+= pending; pending = 0
        return 13 + Int(wrote)
    }
}
