import AppKit
import CodecastBT
import CoreBluetooth
import SwiftUI

/// The newest settings channel, so the session thread can close it before it drops the link.
private final class ControlBox: @unchecked Sendable {
    private let lock = NSLock()
    private var control: HeadphoneControl?
    func set(_ c: HeadphoneControl) { lock.withLock { control = c } }
    func closeAndWait() { lock.withLock { control }?.close(wait: 4) }
}

@MainActor
final class Model: NSObject, ObservableObject, CBCentralManagerDelegate {
    @Published var devices: [CodecastDevice] = []
    @Published var state: Session.State = .ended(error: nil)
    @Published var stats: StreamStats?
    @Published var delayMs: Double?
    @Published var bluetoothDenied = false
    @Published var headphones: HeadphoneState?      // battery and noise control, while the settings channel is open
    @Published var note: String?
    private var control: HeadphoneControl?, controlAddress = "", nextControlTry = Date.distantPast, panelSeen = Date.distantPast
    private let controlBox = ControlBox()
    private var ticks = 0
    @AppStorage("address") var address = ""
    @AppStorage("rate") var rate = 48000
    @AppStorage("kbps") var kbps = 0
    @AppStorage("streamLevel") var level = 0.5
    private var session: Session?
    private var central: CBCentralManager?
    private var timer: Timer?
    private var quitting = false
    private var terminate: DispatchSourceSignal?

    override init() {
        super.init()
        Log.write("app: started")
        central = CBCentralManager(delegate: self, queue: .main)        // asks for Bluetooth access
        // Asked to end from outside: hand the headphones back first.
        signal(SIGTERM, SIG_IGN)
        terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminate?.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.quit() } }
        terminate?.resume()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    nonisolated func centralManagerDidUpdateState(_ c: CBCentralManager) {
        MainActor.assumeIsolated {
            bluetoothDenied = CBManager.authorization == .denied
            if c.state == .poweredOn { refresh(); autostart() }
        }
    }

    /// `--connect <part of a name>`: used for testing.
    private var autostarted = false
    private func autostart() {
        let args = CommandLine.arguments
        guard !autostarted, let i = args.firstIndex(of: "--connect"), i + 1 < args.count else { return }
        autostarted = true
        guard let d = devices.first(where: { $0.name.localizedCaseInsensitiveContains(args[i + 1]) }) else { return }
        address = d.address
        connect()
    }

    func refresh() {
        guard CBManager.authorization == .allowedAlways else { return }
        devices = CCPairedAudioDevices()
        if !devices.contains(where: { $0.address == address }) { address = (devices.first { $0.connected } ?? devices.first)?.address ?? "" }
    }

    var selected: CodecastDevice? { devices.first { $0.address == address } }
    private var streaming: Bool { if case .streaming = state { true } else { false } }

    /// The headphones take one settings client at a time, so when not streaming the channel is only
    /// held while the panel is open (and shortly after); their phone app can have it otherwise.
    private func updateControl() {
        ticks += 1
        if NSApp.windows.contains(where: { $0.isVisible && $0.frame.width >= 300 }) {
            panelSeen = Date()
            if session == nil, ticks % 4 == 0 { refresh() }
        }
        let testing = CommandLine.arguments.contains("--try-noise")
        let wanted = !address.isEmpty && (streaming || session == nil && (panelSeen.timeIntervalSinceNow > -20 || testing) && selected?.connected == true)
        if let c = control, !wanted || controlAddress != address {
            c.close(); control = nil; headphones = nil; note = nil
        }
        if !wanted { headphones = nil }
        guard wanted, control == nil, nextControlTry <= Date() else { return }
        controlAddress = address
        nextControlTry = Date().addingTimeInterval(10)
        let token = UUID()
        controlToken = token
        controlWorked = false
        let c = HeadphoneControl(address: address) { new, note in
            DispatchQueue.main.async { [weak self] in
                guard let self, controlToken == token, control != nil else { return }
                if new != nil || !controlWorked { headphones = new }      // keep the last values while it reopens
                self.note = note
                if new == nil {
                    // A channel that worked and then closed (the headphones do that now and then) is reopened soon.
                    nextControlTry = Date().addingTimeInterval(controlWorked || streaming ? 2 : 10)
                    if controlWorked { self.note = nil }
                    control = nil; controlWorked = false
                } else { controlWorked = true; tryNoise() }
            }
        }
        control = c
        controlBox.set(c)
    }
    private var controlToken = UUID()
    private var controlWorked = false

    func set(_ c: HeadphoneControl.Change) {
        guard let control else { note = "Reconnecting to the headphones' settings; try again in a moment."; return }
        switch c {                      // shown at once; the headphones' answer corrects it
        case .mode(let m): headphones?.mode = m
        case .ambientLevel(let v): headphones?.ambientLevel = v; headphones?.autoAmbient = headphones?.autoAmbient.map { _ in false }
        case .autoAmbient(let v): headphones?.autoAmbient = v
        case .focusOnVoice(let v): headphones?.focusOnVoice = v
        }
        note = nil
        control.send(c)
    }

    /// `--try-noise`: switches through two modes and back once, for testing.
    private var triedNoise = false
    private func tryNoise() {
        guard CommandLine.arguments.contains("--try-noise"), !triedNoise, let h = headphones, let was = h.mode else { return }
        triedNoise = true
        for m in h.modes.prefix(2).filter({ $0 != was }) + [was] { control?.send(.mode(m)) }
    }

    private func tick() {
        updateControl()
        guard let session else {
            if CBManager.authorization == .allowedAlways { HeadphoneVolume.restorePending() }
            return
        }
        stats = session.stats
        delayMs = session.delayMs
    }

    var busy: Bool { session != nil }
    /// Slider position to gain; the Mac's own volume is applied on top (OutputDevice.gain).
    private var gain: Float { Float(level * level) }
    func levelChanged() { session?.setLevel(gain) }

    func connect() {
        guard session == nil, !address.isEmpty else { return }
        var o = Session.Options()
        o.sampleRate = rate; o.fixedKbps = kbps == 0 ? nil : kbps; o.level = gain
        o.beforeDrop = { [controlBox] in controlBox.closeAndWait() }
        state = .connecting("Connecting")
        let s = Session(address: address, options: o) { new in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                state = new
                if case .ended = new {
                    session = nil; stats = nil; delayMs = nil
                    refresh()
                    if quitting { NSApp.terminate(nil) }
                }
            }
        }
        session = s
        s.start()
    }
    func disconnect() { session?.stop() }
    func quit() {
        guard session != nil else { NSApp.terminate(nil); return }
        quitting = true
        disconnect()
    }
}

struct CodecastApp: App {
    @StateObject private var model = Model()
    var body: some Scene {
        MenuBarExtra {
            Panel(model: model)
        } label: {
            if case .streaming = model.state { Image(systemName: "headphones.circle.fill") } else { Image(systemName: "headphones") }
        }
        .menuBarExtraStyle(.window)
    }
}

struct Panel: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            status
            if let h = model.headphones { HeadphoneSettings(model: model, state: h) }
            if let note = model.note { Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            Divider()
            Group {
                Picker("Headphones", selection: model.$address) {
                    if model.devices.isEmpty { Text("None paired").tag("") }
                    ForEach(model.devices, id: \.address) { Text($0.name).tag($0.address) }
                }
                Picker("Sample rate", selection: model.$rate) {
                    Text("48 kHz").tag(48000); Text("96 kHz").tag(96000)
                }
                Picker("LDAC bitrate", selection: model.$kbps) {
                    Text("Adaptive").tag(0); Text("990 kbps").tag(990); Text("660 kbps").tag(660); Text("330 kbps").tag(330)
                }
            }
            .disabled(model.busy)
            HStack {
                Text("Level")
                Slider(value: model.$level, in: 0...1).onChange(of: model.level) { model.levelChanged() }
            }
            HStack {
                Button(model.busy ? "Disconnect" : "Connect") { model.busy ? model.disconnect() : model.connect() }
                    .keyboardShortcut(.defaultAction).disabled(model.address.isEmpty)
                Spacer()
                Button("Show Log") { NSWorkspace.shared.open(Log.url) }
                Button("Quit") { model.quit() }
            }
        }
        .padding(14).frame(width: 400)
        .onAppear { if !model.busy { model.refresh() } }
    }

    @ViewBuilder private var status: some View {
        switch model.state {
        case .streaming(let c):
            VStack(alignment: .leading, spacing: 3) {
                Text("\(c.codec.rawValue) · \(c.sampleRate / 1000) kHz").font(.headline)
                if let s = model.stats {
                    Text("\(s.kbps) kbps" + (s.drops > 0 ? " · \(s.drops) dropouts" : "") + (model.delayMs.map { " · \(Int($0)) ms delay" } ?? ""))
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        case .connecting(let what):
            HStack { ProgressView().controlSize(.small); Text(what) }
        case .ended(let error):
            VStack(alignment: .leading, spacing: 3) {
                if model.selected?.connected == true {
                    Text(model.headphones?.codec.map { "\($0) through macOS" } ?? "Connected through macOS").font(.headline)
                } else { Text("Not connected").font(.headline) }
                if model.bluetoothDenied { Text("Allow Codecast in System Settings › Privacy & Security › Bluetooth.").font(.callout) }
                if let error { Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }
}

/// The slider's own position while it is dragged. (@State needs a macro the Command Line Tools lack.)
final class SliderPosition: ObservableObject {
    @Published var level = 10.0
    var dragging = false
}

/// Battery and noise control.
struct HeadphoneSettings: View {
    @ObservedObject var model: Model
    var state: HeadphoneState
    @StateObject private var slider = SliderPosition()

    var body: some View {
        if !state.batteries.isEmpty {
            HStack(spacing: 14) {
                ForEach(state.batteries) { b in
                    HStack(spacing: 4) {
                        Image(systemName: icon(b)).foregroundStyle(b.percent <= 15 && !b.charging ? .red : .secondary)
                        Text(b.part == .both ? "\(b.percent)%" : "\(b.part.rawValue) \(b.percent)%").monospacedDigit()
                    }
                }
            }.font(.callout)
        }
        if !state.modes.isEmpty {
            Picker("Noise control", selection: Binding(get: { state.mode }, set: { if let m = $0 { model.set(.mode(m)) } })) {
                ForEach(state.modes) { Text($0.rawValue).tag(Optional($0)) }
            }.pickerStyle(.segmented).labelsHidden()
        }
        if state.mode == .ambient {
            if let auto = state.autoAmbient {
                Toggle("Adjust ambient sound automatically", isOn: Binding(get: { auto }, set: { model.set(.autoAmbient($0)) }))
            }
            if let now = state.ambientLevel, state.autoAmbient != true {
                HStack {
                    Text("Ambient level")
                    Slider(value: $slider.level, in: Double(state.ambientRange.lowerBound)...Double(max(state.ambientRange.upperBound, state.ambientRange.lowerBound + 1))) {
                        slider.dragging = $0
                        if !$0 { model.set(.ambientLevel(Int(slider.level.rounded()))) }
                    }
                    Text("\(Int(slider.level.rounded()))").monospacedDigit().frame(width: 22, alignment: .trailing)
                }
                .onAppear { slider.level = Double(now) }
                .onChange(of: now) { if !slider.dragging { slider.level = Double(now) } }
            }
            if let voice = state.focusOnVoice {
                Toggle("Focus on voices", isOn: Binding(get: { voice }, set: { model.set(.focusOnVoice($0)) }))
            }
        }
    }

    private func icon(_ b: BatteryLevel) -> String {
        if b.charging { return "battery.100percent.bolt" }
        return switch b.percent { case ..<13: "battery.0percent"; case ..<38: "battery.25percent"; case ..<63: "battery.50percent"; case ..<88: "battery.75percent"; default: "battery.100percent" }
    }
}
