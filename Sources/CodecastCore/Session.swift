import CodecastBT
import Foundation
import Synchronization

/// One connection to one pair of headphones: take them from macOS, agree on a codec, stream,
/// hand them back. Runs on its own thread; `onState` is called from there.
public final class Session: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case connecting(String)
        case streaming(StreamConfig)
        case ended(error: String?)
    }
    public struct Options: Sendable {
        public var codec: Codec?            // nil: the best the headphones offer
        public var sampleRate = 48000
        public var fixedKbps: Int?
        public var level: Float = 0.25
        /// Called before the Bluetooth link is dropped, so the settings channel can close first.
        public var beforeDrop: (@Sendable () -> Void)?
        public init() {}
    }

    private let address: String, options: Options
    private let onState: @Sendable (State) -> Void
    private let stopFlag = Atomic<Bool>(false)
    private let lock = NSLock()
    private var streamer: Streamer?
    private var level: Float
    private var signaling: Signaling?
    private var silence: SilenceGuard?      // session thread only

    public init(address: String, options: Options, onState: @escaping @Sendable (State) -> Void) {
        self.address = address; self.options = options; self.onState = onState; level = options.level
    }

    public var stats: StreamStats? { lock.withLock { streamer }?.stats }
    public var delayMs: Double? { lock.withLock { signaling }?.delayMs }
    public func setLevel(_ v: Float) { lock.withLock { level = v; streamer?.userLevel = v } }
    public func start() { Thread.detachNewThread { [self] in run() } }
    public func stop() { stopFlag.store(true, ordering: .relaxed) }
    private var stopping: Bool { stopFlag.load(ordering: .relaxed) }

    private struct Failure: Error, CustomStringConvertible { var description: String }

    private func run() {
        var error: String?
        var linkGone = false
        do { linkGone = try connectAndStream() } catch let e { error = stopping ? nil : "\(e)" }
        lock.withLock { streamer = nil; signaling = nil }
        defer { silence?.end(); silence = nil }
        if let error { Log.write("session: \(error)") }
        if !linkGone {
            onState(.connecting("Handing the headphones back to macOS"))
            options.beforeDrop?()
            _ = CCRunHelper("drop", address, 10)
            Thread.sleep(forTimeInterval: 1.5)
            let back = CCRunHelper("connect", address, 12) == 0
            Log.write("session: hand-back \(back ? "done" : "failed")")
            if back { HeadphoneVolume.restore(address, wait: 8) }
        } else if !stopping { error = "The headphones disconnected" }
        onState(.ended(error: error))
    }

    /// Returns true when the headphones went away by themselves.
    private func connectAndStream() throws -> Bool {
        guard CCPrivateAPIAvailable() else { throw Failure(description: "This macOS version no longer has the Bluetooth interfaces Codecast needs") }
        let started = Date()
        options.beforeDrop?()
        prepareVolume()
        let (control, sig) = try takeSignaling()
        defer { control.close() }
        lock.withLock { signaling = sig }

        onState(.connecting("Choosing a codec"))
        var offers: [(seid: UInt8, config: StreamConfig, delay: Bool)] = [], names: [String] = []
        for ep in try sig.discover(timeout: 3) where ep.isAudioSink {
            let caps = try sig.capabilities(ep.seid)
            guard let c = caps.first(where: { $0.category == Capability.codec }) else { continue }
            names.append(Codec.describe(c.value) + (Codec.identify(c.value) != nil ? " <" + c.value.map { String(format: "%02x", $0) }.joined() + ">" : ""))
            if !ep.inUse, let config = StreamConfig.choose(from: c.value, preferredRate: options.sampleRate) {
                offers.append((ep.seid, config, caps.contains { $0.category == Capability.delayReporting }))
            }
        }
        Log.write("session: headphones offer \(names.joined(separator: ", "))")
        let wanted = options.codec.map { [$0] } ?? Codec.allCases
        guard let pick = wanted.lazy.compactMap({ w in offers.first { $0.config.codec == w } }).first else {
            let what = options.codec?.rawValue ?? "LDAC"
            throw Failure(description: "These headphones don't offer \(what) right now. Check the sound quality setting in their app.")
        }
        var caps = [Capability(Capability.transport), Capability(Capability.codec, pick.config.element)]
        if pick.delay { caps.append(Capability(Capability.delayReporting)) }
        try sig.send(.setConfiguration, [pick.seid << 2, 1 << 2] + Capability.encode(caps))
        try sig.send(.open, [pick.seid << 2])
        Log.write("session: configured \(pick.config.codec.rawValue) \(pick.config.sampleRate) Hz")
        if stopping { throw Failure(description: "Stopped") }

        onState(.connecting("Opening the audio channel"))
        var code: Int32 = 0
        guard let media = CCOpenChannel(address, 0x19, 30, &code) else {
            _ = try? sig.send(.abort, [pick.seid << 2])
            throw Failure(description: "The audio channel did not open (code \(code))")
        }
        defer { media.close() }
        Log.write("session: audio channel open, MTU \(media.mtu)")
        guard let encoder = makeEncoder(pick.config, mtu: Int(media.mtu)) else {
            throw Failure(description: "\(pick.config.codec.rawValue) does not fit this connection (packet size \(media.mtu))")
        }
        try sig.send(.start, [pick.seid << 2])
        let s = try Streamer(fd: media.fd, mtu: Int(media.mtu), encoder: encoder, rate: Double(pick.config.sampleRate),
                             fixedKbps: pick.config.codec == .ldac ? options.fixedKbps : nil) { try SystemCapture() }
        lock.withLock { s.userLevel = level; streamer = s }
        s.start()
        silence?.end(); silence = nil
        Log.write(String(format: "session: streaming %.1f s after Connect", Date().timeIntervalSince(started)))
        onState(.streaming(pick.config))

        while !stopping, s.end == nil, !sig.isClosed, !sig.sinkEnded {
            if sig.takeSinkSuspend() { _ = try? sig.send(.start, [pick.seid << 2]) }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if stopping {
            silence = SilenceGuard()        // until macOS has them back at their old volume
            s.stop()
            _ = try? sig.send(.suspend, [pick.seid << 2], timeout: 1.5)
            _ = try? sig.send(.close, [pick.seid << 2], timeout: 1.5)
            return false
        }
        // The headphones are gone but music may still be playing: keep it off the speakers.
        OutputDevice.muteCurrent()
        s.stop()
        if sig.isClosed || s.end == .linkClosed { return true }
        throw Failure(description: "Streaming stopped (\(s.end.map { "\($0)" } ?? "closed by the headphones"))")
    }

    /// The headphones' own volume can only be set while macOS has them.
    private func prepareVolume() {
        onState(.connecting("Setting the headphones' volume"))
        silence = SilenceGuard()
        if CCRunHelper("state", address, 3) != 0 { _ = CCRunHelper("connect", address, 12) }
        if HeadphoneVolume.raise(address, wait: 3) { return }
        // Connected, but without macOS's audio profile (as after a stream that was cut off).
        _ = CCRunHelper("drop", address, 10)
        Thread.sleep(forTimeInterval: 0.8)
        _ = CCRunHelper("connect", address, 12)
        if !HeadphoneVolume.raise(address, wait: 8) { Log.write("volume: macOS shows no volume for the headphones; left as it is") }
    }

    /// The headphones treat the first audio channel as signaling, and macOS opens one whenever they
    /// connect. So let macOS connect them, then take over on that same connection.
    private func takeSignaling() throws -> (CodecastChannel, Signaling) {
        var why = ""
        for attempt in 1...6 {
            if stopping { throw Failure(description: "Stopped") }
            onState(.connecting(attempt == 1 ? "Connecting" : "Connecting (try \(attempt) of 6)"))
            if attempt > 2 {                    // twice in a row: start over with a new connection
                _ = CCRunHelper("drop", address, 10)
                Thread.sleep(forTimeInterval: 0.8)
            }
            if CCRunHelper("state", address, 3) != 0 { _ = CCRunHelper("connect", address, 12) }
            // Taking over before macOS has finished connecting would only start the race again.
            if attempt > 1 { _ = HeadphoneVolume.isVisible(address, wait: 5) }
            var code: Int32 = 0
            let t0 = Date()
            if let ch = CCTakeChannel(address, 0x19, 8, &code) {
                let sig = Signaling(fd: ch.fd)
                if let eps = try? sig.discover(timeout: 2), !eps.isEmpty {
                    Log.write(String(format: "session: signaling is ours on try %d after %.2f s, MTU %d", attempt, Date().timeIntervalSince(t0), ch.mtu))
                    return (ch, sig)
                }
                why = "macOS kept the audio channel"
                ch.close()
            } else {
                switch code {
                case -20: why = "they are not connected; are they on and out of their case?"
                case -22: why = "macOS did not let go of the audio channel"
                case -21: why = "the request for the audio channel was not answered"
                default: why = "the audio channel was refused (code \(code))"
                }
            }
            Log.write("session: try \(attempt) failed: \(why)")
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw Failure(description: "Couldn't connect: \(why)")
    }
}
