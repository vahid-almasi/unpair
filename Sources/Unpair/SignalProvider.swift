import AppKit
import CoreAudio
import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt
import UnpairCore

/// Reads machine state cheaply. Every call is a handful of CoreGraphics, IORegistry or CoreAudio lookups.
final class SignalProvider {
    /// Lock state from com.apple.screenIsLocked / screenIsUnlocked notifications, once one has arrived.
    /// Before that, the login session dictionary gives the state at launch.
    var notifiedLocked: Bool?
    /// From the last `current(...)`: apps with audio open on each connected audio device (macOS 14.2+).
    private(set) var audioHolders: [String: [AudioDevices.Holder]] = [:]
    /// Connected audio devices without a matching CoreAudio output: their rule uses the fallback signal.
    private(set) var unmatchedAudio: Set<String> = []
    /// Display sleep from NSWorkspace screensDidSleep / screensDidWake, once one has arrived.
    var notifiedDisplayAsleep: Bool?

    /// `ignoredApps`: per device address, holder keys that do not count as playing.
    func current(devices: [DeviceSnapshot] = [], ignoredApps: [String: Set<String>] = [:], now: Date = Date()) -> SystemSignals {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: now)
        var perDevice: [String: Bool] = [:]
        var holders: [String: [AudioDevices.Holder]] = [:]
        var unmatched = Set<String>()
        let outputs = AudioDevices.outputs()
        let processes = AudioDevices.processHolders()
        for d in devices where d.isConnected && d.kind == .audio {
            guard let id = AudioDevices.match(address: d.address, name: d.name, in: outputs) else {
                unmatched.insert(d.address)
                continue
            }
            if let processes {
                // Who has output running on this device; ignored apps do not count.
                let onDevice = processes.filter { $0.devices.contains(id) }.map(\.holder)
                holders[d.address] = onDevice
                let ignored = ignoredApps[d.address] ?? []
                perDevice[d.address] = onDevice.contains { !ignored.contains($0.key) }
            } else {
                perDevice[d.address] = AudioDevices.isRunningSomewhere(id)
            }
        }
        audioHolders = holders
        unmatchedAudio = unmatched
        let input = Self.nonBluetoothInput(builtInUsable: !inClamshellMode())
        return SystemSignals(
            now: now,
            userIdleSeconds: userIdleSeconds(),
            audioPlaying: fallbackAudioPlaying(),
            deviceAudioRunning: perDevice,
            lidClosed: lidClosed(),
            screenLocked: screenLocked(),
            minuteOfDay: (comps.hour ?? 0) * 60 + (comps.minute ?? 0),
            otherKeyboardAvailable: input.keyboard,
            otherPointerAvailable: input.pointer,
            displayAsleep: displayAsleep()
        )
    }

    // MARK: Idle

    /// Seconds since the last keyboard, mouse or trackpad input in this login session.
    /// CGEventSource needs no permission; HIDIdleTime is the fallback.
    func userIdleSeconds() -> TimeInterval {
        if let anyInput = CGEventType(rawValue: ~0) {
            let s = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
            if s.isFinite && s >= 0 { return s }
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return 0 }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber
        return (value?.doubleValue ?? 0) / 1_000_000_000
    }

    // MARK: Audio

    /// Used only for devices without a matching CoreAudio output: the default output is running, or
    /// coreaudiod holds an "audio-out" power assertion (what `pmset -g assertions` shows).
    func fallbackAudioPlaying() -> Bool {
        if let id = AudioDevices.defaultOutput(), AudioDevices.isRunningSomewhere(id) { return true }
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
              let byPid = unmanaged?.takeRetainedValue() as? [AnyHashable: Any] else { return false }
        for (_, value) in byPid {
            for a in (value as? [[String: Any]]) ?? [] {
                let text = a.map { "\($0.key)=\($0.value)" }.joined(separator: " ").lowercased()
                if text.contains("audio-out") { return true }
            }
        }
        return false
    }

    // MARK: Lid and lock

    private func rootDomainBool(_ key: String) -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
    }

    private func clamshellState() -> Bool? { rootDomainBool("AppleClamshellState") }

    /// Desktops (Mac mini, Studio, Pro, iMac) have no AppleClamshellState; the lid trigger is hidden there.
    func hasLid() -> Bool { clamshellState() != nil }

    /// The lid is closed and the Mac is going to sleep because of it. In clamshell mode (an external
    /// display keeps the Mac awake) AppleClamshellCausesSleep is false: the lid is shut but the user is
    /// working, often with the very keyboard and mouse a lid rule would drop, so that does not count.
    func lidClosed() -> Bool {
        guard clamshellState() == true else { return false }
        return rootDomainBool("AppleClamshellCausesSleep") ?? true
    }

    /// Lid shut while an external display keeps the Mac awake: the built-in keyboard and trackpad are
    /// out of reach. A shut lid that sleeps the Mac does not count, opening it brings them back.
    func inClamshellMode() -> Bool {
        clamshellState() == true && rootDomainBool("AppleClamshellCausesSleep") == false
    }

    /// Usable keyboard and pointer that are not Bluetooth: built-in ones (unless in clamshell mode), or
    /// wired (USB) ones. Read from the IORegistry, which needs no Input Monitoring permission.
    static func nonBluetoothInput(builtInUsable: Bool) -> (keyboard: Bool, pointer: Bool) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"), &iterator) == KERN_SUCCESS
        else { return (true, true) } // cannot tell: do not block rules
        defer { IOObjectRelease(iterator) }
        func value(_ s: io_object_t, _ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        var keyboard = false
        var pointer = false
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard (value(service, "PrimaryUsagePage") as? Int) == 1,
                  let usage = value(service, "PrimaryUsage") as? Int, usage == 2 || usage == 6 else { continue }
            let builtIn = (value(service, "Built-In") as? Bool) ?? false
            let transport = (value(service, "Transport") as? String) ?? ""
            // Only built-in (reachable) or USB count; Bluetooth and virtual devices do not.
            guard builtIn ? builtInUsable : transport == "USB" else { continue }
            if usage == 6 { keyboard = true } else { pointer = true }
        }
        return (keyboard, pointer)
    }

    // MARK: Lid notifications

    private var lidNotifyPort: IONotificationPortRef?
    private var lidNotification: io_object_t = 0
    private var onLidChange: (() -> Void)?

    /// Calls `handler` on the main queue when the lid opens or closes, so a lid rule can act before sleep.
    func observeLid(_ handler: @escaping () -> Void) {
        onLidChange = handler
        guard lidNotifyPort == nil else { return } // already registered: only the handler changes
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        defer { IOObjectRelease(service) }
        IONotificationPortSetDispatchQueue(port, .main)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = IOServiceAddInterestNotification(port, service, kIOGeneralInterest, { context, _, messageType, _ in
            // kIOPMMessageClamshellStateChange = iokit_family_msg(sub_iokit_powermanagement, 0x100)
            guard messageType == 0xE003_4100, let context else { return }
            Unmanaged<SignalProvider>.fromOpaque(context).takeUnretainedValue().onLidChange?()
        }, context, &lidNotification)
        if status == KERN_SUCCESS { lidNotifyPort = port } else { IONotificationPortDestroy(port) }
    }

    func screenLocked() -> Bool {
        if let notified = notifiedLocked { return notified }
        return Self.sessionSaysLocked()
    }

    func displayAsleep() -> Bool {
        if let notified = notifiedDisplayAsleep { return notified }
        return CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }

    static func sessionSaysLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
}

/// CoreAudio helpers: find a Bluetooth device's own output and read or set its state.
enum AudioDevices {
    struct Output {
        let id: AudioObjectID
        let uid: String
        let name: String
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultOutput() -> AudioObjectID? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    static func outputs() -> [Output] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            var streams = address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput)
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamSize) == noErr, streamSize > 0 else { return nil }
            return Output(id: id, uid: string(id, kAudioDevicePropertyDeviceUID) ?? "",
                          name: string(id, kAudioObjectPropertyName) ?? "")
        }
    }

    static func uid(of id: AudioObjectID) -> String? { string(id, kAudioDevicePropertyDeviceUID) }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    /// Bluetooth audio devices put the address in their UID ("38-18-4C-E9-EB-2C:output"); fall back to the name.
    static func match(address: String, name: String, in outputs: [Output]) -> AudioObjectID? {
        let dashed = normalizeAddress(address)
        let colon = dashed.replacingOccurrences(of: "-", with: ":")
        if let hit = outputs.first(where: { $0.uid.lowercased().contains(dashed) || $0.uid.lowercased().contains(colon) }) {
            return hit.id
        }
        return outputs.first(where: { $0.name == name })?.id
    }

    /// kAudioDevicePropertyDeviceIsRunningSomewhere: some process has an IO stream open on the device.
    static func isRunningSomewhere(_ id: AudioObjectID) -> Bool {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &running) == noErr && running != 0
    }

    /// An app with an output stream running.
    struct Holder: Hashable {
        let bundleID: String?
        let pid: pid_t
        let name: String
        /// What the ignore list stores: the bundle id, or the process name for command line tools.
        var key: String { bundleID ?? name }
    }

    /// Processes with output running and the devices they use, from the CoreAudio process objects.
    /// Nil before macOS 14.2, where those do not exist: callers fall back to DeviceIsRunningSomewhere.
    static func processHolders() -> [(holder: Holder, devices: Set<AudioObjectID>)]? {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return nil }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &processes) == noErr else { return nil }
        return processes.compactMap { process in
            guard uint32(process, kAudioProcessPropertyIsRunningOutput) == 1 else { return nil }
            var devAddr = address(kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput)
            var devSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(process, &devAddr, 0, nil, &devSize) == noErr, devSize > 0 else { return nil }
            var devices = [AudioObjectID](repeating: 0, count: Int(devSize) / MemoryLayout<AudioObjectID>.size)
            guard AudioObjectGetPropertyData(process, &devAddr, 0, nil, &devSize, &devices) == noErr else { return nil }
            let pid = pid_t(bitPattern: uint32(process, kAudioProcessPropertyPID) ?? 0)
            let bundleID = string(process, kAudioProcessPropertyBundleID).flatMap { $0.isEmpty ? nil : $0 }
            return (Holder(bundleID: bundleID, pid: pid, name: displayName(pid: pid, bundleID: bundleID)), Set(devices))
        }
    }

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var addr = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    /// "Google Chrome" for apps, the executable name for command line tools.
    private static func displayName(pid: pid_t, bundleID: String?) -> String {
        if pid > 0, let app = NSRunningApplication(processIdentifier: pid), let name = app.localizedName { return name }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if pid > 0, proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            return URL(fileURLWithPath: String(cString: buffer)).lastPathComponent
        }
        return bundleID ?? "pid \(pid)"
    }

    static func isMuted(_ id: AudioObjectID) -> Bool? {
        var addr = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &muted) == noErr else { return nil }
        return muted != 0
    }

    @discardableResult
    static func setMuted(_ id: AudioObjectID, _ muted: Bool) -> Bool {
        var addr = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        guard AudioObjectHasProperty(id, &addr) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(id, &addr, &settable) == noErr, settable.boolValue else { return false }
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }
}

/// Mutes the current default output and remembers what to put back, per device Unpair muted it for.
/// The record is saved to disk, so a quit, crash or update never leaves the Mac muted for good.
@MainActor
final class OutputMuter {
    /// Key for the system volume fallback (outputs without a mute control).
    static let systemKey = "system-volume"

    struct Saved: Codable, Equatable {
        /// Mute state before Unpair touched this output.
        var wasMuted: Bool
        /// Devices (normalized addresses) whose rule muted it; restored when the last one is done.
        var holders: Set<String>
    }

    private let stateURL: URL
    /// Keyed by audio device UID, or `systemKey`.
    private(set) var saved: [String: Saved]

    init(stateURL: URL) {
        self.stateURL = stateURL
        let data = try? Data(contentsOf: stateURL)
        saved = data.flatMap { try? JSONDecoder().decode([String: Saved].self, from: $0) } ?? [:]
    }

    /// Devices Unpair currently holds a mute for.
    var holders: Set<String> { saved.values.reduce(into: Set()) { $0.formUnion($1.holders) } }

    func mute(for address: String) {
        let holder = normalizeAddress(address)
        defer { persist() }
        if let id = AudioDevices.defaultOutput(), let uid = AudioDevices.uid(of: id), let wasMuted = AudioDevices.isMuted(id) {
            hold(uid, wasMuted: wasMuted, by: holder)
            if AudioDevices.setMuted(id, true) { return }
        }
        // Devices without a mute control: fall back to the system volume.
        if saved[Self.systemKey] == nil {
            hold(Self.systemKey, wasMuted: Self.osascript("output muted of (get volume settings)") == "true", by: holder)
        } else {
            hold(Self.systemKey, wasMuted: false, by: holder)
        }
        _ = Self.osascript("set volume with output muted")
    }

    /// Puts back what `address` muted, once no other device still needs that output muted.
    /// Returns true when anything was restored or released.
    @discardableResult
    func restore(for address: String) -> Bool {
        let holder = normalizeAddress(address)
        let keys = saved.filter { $0.value.holders.contains(holder) }.map(\.key)
        guard !keys.isEmpty else { return false }
        for key in keys {
            saved[key]?.holders.remove(holder)
            if saved[key]?.holders.isEmpty == true, let entry = saved.removeValue(forKey: key) { put(key, back: entry.wasMuted) }
        }
        persist()
        return true
    }

    /// The user asked to unmute: put everything back.
    func restoreAll() {
        for (key, entry) in saved { put(key, back: entry.wasMuted) }
        saved.removeAll()
        persist()
    }

    /// The first holder records the state before Unpair; later holders only join.
    private func hold(_ key: String, wasMuted: Bool, by holder: String) {
        if saved[key] == nil { saved[key] = Saved(wasMuted: wasMuted, holders: []) }
        saved[key]?.holders.insert(holder)
    }

    private func put(_ key: String, back wasMuted: Bool) {
        if key == Self.systemKey {
            if !wasMuted { _ = Self.osascript("set volume without output muted") }
            return
        }
        if let out = AudioDevices.outputs().first(where: { $0.uid == key }) { AudioDevices.setMuted(out.id, wasMuted) }
    }

    private func persist() {
        do {
            if saved.isEmpty {
                if FileManager.default.fileExists(atPath: stateURL.path) { try FileManager.default.removeItem(at: stateURL) }
            } else {
                try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(saved).write(to: stateURL, options: .atomic)
            }
        } catch {
            log.error("could not save mute state: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func osascript(_ script: String) -> String {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", script]
        task.standardOutput = pipe
        guard (try? task.run()) != nil else { return "" }
        task.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
