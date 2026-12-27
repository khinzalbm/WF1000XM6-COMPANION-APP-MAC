import AudioToolbox
import CoreAudio
import Foundation

/// The headphones' own volume. macOS cannot change it while we stream, so it is raised to a working
/// level before they are taken over and put back afterwards. The previous level is kept on disk
/// until it has been restored, so it survives a lost connection or a crash.
public enum HeadphoneVolume {
    static let working: Float32 = 0.7
    private static let key = "headphoneVolumeToRestore"
    private static var saved: [String: Double] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    private static func device(_ address: String) -> AudioObjectID? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr, size > 0 else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return nil }
        let want = address.replacingOccurrences(of: ":", with: "-").lowercased()
        return ids.first { id in
            guard id != 0, let uid = OutputDevice.uid(id)?.replacingOccurrences(of: ":", with: "-").lowercased(), uid.hasPrefix(want) else { return false }
            return volume(id) != nil
        }
    }
    private static func volume(_ d: AudioObjectID) -> Float32? {
        audioProperty(d, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput, Float32(0))
    }
    private static func set(_ d: AudioObjectID, _ v: Float32) -> Bool {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var x = v
        return AudioObjectSetPropertyData(d, &a, 0, nil, 4, &x) == noErr
    }
    private static func wait(_ address: String, _ seconds: Double) -> AudioObjectID? {
        let end = Date().addingTimeInterval(seconds)
        while true {
            if let d = device(address) { return d }
            if Date() > end { return nil }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// Whether macOS has finished connecting them as an audio output.
    static func isVisible(_ address: String, wait seconds: Double) -> Bool { wait(address, seconds) != nil }

    /// Call while the headphones are connected to macOS, with sound muted.
    /// Returns false when macOS has no audio output for them (yet).
    static func raise(_ address: String, wait seconds: Double) -> Bool {
        guard let d = wait(address, seconds), let v = volume(d) else { return false }
        guard v < working - 0.02 else { Log.write("volume: headphones already at \(Int(v * 100))%"); return true }
        if saved[address] == nil { saved[address] = Double(v) }
        let ok = set(d, working)
        Thread.sleep(forTimeInterval: 0.5)      // let it reach the headphones before the link drops
        Log.write("volume: headphones \(Int(v * 100))% -> \(Int((volume(d) ?? -1) * 100))%\(ok ? "" : " (refused)")")
        return true
    }

    /// Puts the previous level back once macOS has the headphones again.
    static func restore(_ address: String, wait seconds: Double) {
        guard let v = saved[address], let d = wait(address, seconds) else { return }
        guard set(d, Float32(v)) else { return }
        saved[address] = nil
        Log.write("volume: headphones back to \(Int(v * 100))%")
        Thread.sleep(forTimeInterval: 0.3)
    }

    /// For the app when idle: headphones that dropped out and later came back to macOS.
    public static func restorePending() { for address in saved.keys { restore(address, wait: 0) } }
}

/// Keeps every app silent on every output while it exists.
final class SilenceGuard {
    private var tap = AudioObjectID(0)
    init() {
        let d = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        d.name = "Codecast silence"; d.isPrivate = true; d.muteBehavior = .muted
        if AudioHardwareCreateProcessTap(d, &tap) != noErr { tap = 0 }
    }
    func end() { if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 } }
    deinit { end() }
}
