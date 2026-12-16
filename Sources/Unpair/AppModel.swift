import AppKit
import Combine
import CoreBluetooth
import Foundation
import IOBluetooth
import ServiceManagement
import UnpairCore
import UserNotifications

/// Only what the menu bar icon needs, so the status item is not re-rendered on every check.
final class MenuBarIconState: ObservableObject {
    @Published var paused = false
    /// Bluetooth access is missing: nothing works until the user acts.
    @Published var needsSetup = true
}

enum BluetoothAccess: Equatable {
    case notDetermined
    case requesting
    case allowed
    case denied
}

/// App state and the check loop. Owns the rule engine and carries out its actions.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var devices: [DeviceSnapshot] = []
    @Published private(set) var config: AppConfig {
        didSet {
            let paused = config.isPaused(at: Date())
            if icon.paused != paused { icon.paused = paused }
        }
    }
    let icon = MenuBarIconState()
    @Published private(set) var activity: ActivityLog
    @Published private(set) var lastSignals: SystemSignals?
    @Published private(set) var lastCheck: Date?
    /// Per connected audio device: names of apps with audio open on it (macOS 14.2+).
    @Published private(set) var audioHolders: [String: [AudioDevices.Holder]] = [:]
    /// Connected audio devices Unpair could not match to a CoreAudio output.
    @Published private(set) var unmatchedAudio: Set<String> = []
    @Published private(set) var bluetoothAccess: BluetoothAccess = .notDetermined {
        didSet { icon.needsSetup = bluetoothAccess != .allowed }
    }
    /// Popover: the collapsed group of devices that are neither managed nor connected is open.
    @Published var showOtherDevices = false
    @Published private(set) var loginItemStatus: SMAppService.Status = .notRegistered
    @Published var launchAtLoginError: String?
    /// Devices a rule disconnected in the last hour and that are still off, for "Reconnect" in the popover.
    @Published private(set) var recentDrops: [String: (name: String, at: Date)] = [:]
    /// Unpair muted the Mac and has not put it back yet; the popover offers to unmute.
    @Published private(set) var mutedByUnpair = false
    let hasLid: Bool

    let store: ConfigStore
    private let bluetooth = BluetoothService()
    private let signals = SignalProvider()
    private let muter: OutputMuter
    private var engine = RuleEngine()
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var pendingTick = false
    /// The actions of each check run one batch after the other, never interleaved: a disconnect waits
    /// up to 10 s and the mute 2 s, and lock, timer and connect events can start checks meanwhile.
    private var performing: Task<Void, Never>?
    /// False while another user has the console (fast user switching): this session must not act on
    /// devices the other user may be using, and its idle time says nothing about them.
    private var sessionActive = true

    /// Set when config.json could not be fully read at launch; reported once `start()` runs.
    private let configProblem: ConfigLoadProblem?

    init(store: ConfigStore = ConfigStore(directory: ConfigStore.defaultDirectory)) {
        self.store = store
        self.muter = OutputMuter(stateURL: store.directory.appendingPathComponent("mute-state.json"))
        let loaded = store.loadConfigReportingProblems()
        self.config = loaded.config
        self.configProblem = loaded.problem
        self.activity = store.loadActivity()
        self.hasLid = signals.hasLid()
        icon.paused = config.isPaused(at: Date())
        // A mute left over from an earlier run is restored like any other once the user is back.
        engine.adoptMuted(muter.holders, at: Date())
        mutedByUnpair = !muter.holders.isEmpty
        refreshLoginItem()
    }

    // MARK: Lifecycle

    func start() {
        // Lock state at launch; notifications keep it current afterwards.
        signals.notifiedLocked = SignalProvider.sessionSaysLocked()
        let dnc = DistributedNotificationCenter.default()
        observers.append(dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.signals.notifiedLocked = true
                self?.tick()
            }
        })
        observers.append(dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.signals.notifiedLocked = false
                self?.tick()
            }
        })
        // Access granted in System Settings while Unpair runs: pick it up when the user comes back.
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheckBluetoothAccess() }
        })
        if hasLid { signals.observeLid { [weak self] in MainActor.assumeIsolated { self?.tick() } } }
        observeWorkspace()
        scheduleTimer()
        switch CBManager.authorization {
        case .allowedAlways: bluetoothAllowed()
        case .notDetermined: bluetoothAccess = .notDetermined
        default: bluetoothAccess = .denied
        }
        log.notice("Unpair started, bluetooth access \(String(describing: self.bluetoothAccess), privacy: .public)")
        addEvent(.info, "Unpair started, watching \(managedCount) device(s)")
        if let until = config.pausedUntil { scheduleResumeCheck(at: until) }
        for md in config.devices.values { if let until = md.pausedUntil { scheduleResumeCheck(at: until) } }
        if let problem = configProblem {
            addEvent(problem.isLossy ? .error : .info, problem.message)
            // Rewrite the file in the current format so the same problem is not backed up on every launch,
            // but only once the original is safe in a backup.
            if problem.backup != nil { save() }
        }
    }

    private func observeWorkspace() {
        let wnc = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ body: @escaping @MainActor (AppModel) -> Void) {
            observers.append(wnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { body(self) } }
            })
        }
        on(NSWorkspace.willSleepNotification) { model in
            log.notice("will sleep")
            model.tick() // last chance for rules that hold right now
        }
        on(NSWorkspace.screensDidSleepNotification) { model in
            model.signals.notifiedDisplayAsleep = true
            model.tick()
        }
        on(NSWorkspace.screensDidWakeNotification) { model in
            model.signals.notifiedDisplayAsleep = false
            model.tick()
        }
        on(NSWorkspace.didWakeNotification) { model in
            log.notice("did wake")
            model.engine.resumeAfterGap(at: Date())
            model.tick()
        }
        on(NSWorkspace.sessionDidResignActiveNotification) { model in
            log.notice("session inactive, rules suspended")
            model.sessionActive = false
            model.addEvent(.info, "Another user is active, rules suspended")
        }
        on(NSWorkspace.sessionDidBecomeActiveNotification) { model in
            log.notice("session active")
            model.sessionActive = true
            model.engine.resumeAfterGap(at: Date())
            model.addEvent(.info, "Back in this session, rules active")
            model.tick()
        }
        on(NSWorkspace.screensDidSleepNotification) { model in model.tick() }
        on(NSWorkspace.screensDidWakeNotification) { model in model.tick() }
    }

    /// The first IOBluetooth call asks for permission and blocks until the user answers,
    /// so it runs off the main thread and only after the user pressed the button.
    func requestBluetoothAccess() {
        guard bluetoothAccess != .requesting else { return }
        bluetoothAccess = .requesting
        DispatchQueue.global(qos: .userInitiated).async {
            let paired = (IOBluetoothDevice.pairedDevices() ?? []).count
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Some systems answer without a prompt and keep reporting notDetermined; a non-empty
                    // device list is proof enough that access works.
                    if CBManager.authorization == .allowedAlways || paired > 0 {
                        self.bluetoothAllowed()
                    } else {
                        self.bluetoothAccess = .denied
                    }
                }
            }
        }
    }

    /// Denied or not asked yet, but System Settings now says allowed: start working without a relaunch.
    func recheckBluetoothAccess() {
        guard bluetoothAccess == .denied || bluetoothAccess == .notDetermined,
              CBManager.authorization == .allowedAlways else { return }
        bluetoothAllowed()
    }

    func openBluetoothPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth") {
            NSWorkspace.shared.open(url)
        }
    }

    private func bluetoothAllowed() {
        bluetoothAccess = .allowed
        bluetooth.observeConnections { [weak self] _ in self?.scheduleSoonTick() }
        tick()
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: max(15, config.checkIntervalSeconds), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 5 // let the system coalesce wakeups, this is a cheap background check
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Connect notifications arrive before the link is fully up; check a moment later, once.
    private func scheduleSoonTick() {
        guard !pendingTick else { return }
        pendingTick = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.pendingTick = false
            self?.tick()
        }
    }

    var managedCount: Int { config.devices.values.filter(\.managed).count }

    /// Managed devices that are still paired; the popover counts these, not stale config entries.
    var pairedManagedCount: Int { devices.filter { isManaged($0) }.count }

    var isPaused: Bool { config.isPaused(at: Date()) }

    // MARK: Check loop

    func refreshDevices() {
        guard bluetoothAccess == .allowed else { return }
        devices = bluetooth.pairedDevices()
        // A dropped device that is back, or an old drop, no longer needs a Reconnect button.
        let connected = Set(devices.filter(\.isConnected).map(\.address))
        let stale = recentDrops.filter { connected.contains($0.key) || $0.value.at.timeIntervalSinceNow < -3600 }
        for key in stale.keys { recentDrops.removeValue(forKey: key) }
        for d in devices {
            if var md = config.devices[d.address], md.name != d.name || md.kind != d.kind {
                md.name = d.name
                md.kind = d.kind
                md.rule = md.rule.sanitized(for: d.kind)
                config.devices[d.address] = md
            }
        }
    }

    func tick() {
        recheckBluetoothAccess()
        refreshDevices()
        if let until = config.pausedUntil, until <= Date() {
            config.pausedUntil = nil
            addEvent(.info, "Pause ended")
            save()
        }
        for (address, md) in config.devices {
            if let until = md.pausedUntil, until <= Date() {
                config.devices[address]?.pausedUntil = nil
                addEvent(.info, "Rules apply to \(md.name) again")
                save()
            }
        }
        let ignored = config.devices.mapValues { Set($0.rule.ignoredAudioApps) }
        let s = signals.current(devices: devices, ignoredApps: ignored)
        if audioHolders != signals.audioHolders { audioHolders = signals.audioHolders }
        if unmatchedAudio != signals.unmatchedAudio { unmatchedAudio = signals.unmatchedAudio }
        lastSignals = s
        lastCheck = s.now
        guard bluetoothAccess == .allowed, sessionActive else { return }
        let actions = engine.tick(signals: s, devices: devices, config: config)
        guard !actions.isEmpty else { return }
        for a in actions { log.notice("action: \(String(describing: a), privacy: .public)") }
        let previous = performing
        performing = Task {
            await previous?.value
            await perform(actions)
        }
    }

    private func perform(_ actions: [EngineAction]) async {
        for action in actions {
            switch action {
            case let .disconnect(address, name, mute, reason):
                if mute { muter.mute(for: address) }
                let details = lastSignals?.summary(for: address)
                let ok = await bluetooth.disconnect(address)
                addEvent(ok ? .disconnect : .error,
                         ok ? "Disconnected \(name) (\(reason))" : "Could not disconnect \(name) (\(reason))",
                         address: address, details: details)
                if ok {
                    recentDrops[address] = (name, Date())
                    if config.notifyOnDisconnect { Notifier.post(name: name, address: address, reason: reason) }
                }
                if mute {
                    // Output falls back to the Mac speakers once the device is gone; mute those too.
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    muter.mute(for: address)
                }
            case let .mute(address, name, reason):
                muter.mute(for: address)
                addEvent(.mute, "Muted output for \(name) (\(reason))")
            case let .restoreMute(address, name):
                if muter.restore(for: address) {
                    addEvent(.mute, "Restored mute state for \(name)")
                }
            case let .keptForSafety(_, name, reason):
                addEvent(.info, "Kept \(name) connected (\(reason))")
            case let .gaveUp(_, name, drops):
                addEvent(.info, "\(name) keeps reconnecting (\(drops) drops), leaving it alone until you are back")
            case let .reconnect(address, name, reason):
                let ok = await bluetooth.reconnect(address)
                addEvent(ok ? .reconnect : .error, ok ? "Reconnected \(name) (\(reason))" : "Could not reconnect \(name)")
            }
        }
        mutedByUnpair = !muter.holders.isEmpty
        if !actions.isEmpty { refreshDevices() }
    }

    /// Undo every mute Unpair made, now.
    func unmute() {
        muter.restoreAll()
        engine.forgetMuted()
        mutedByUnpair = false
        addEvent(.mute, "Unmuted (manual)")
    }

    // MARK: Manual actions

    func disconnectNow(_ device: DeviceSnapshot) {
        Task {
            let ok = await bluetooth.disconnect(device.address)
            addEvent(ok ? .disconnect : .error, ok ? "Disconnected \(device.name) (manual)" : "Could not disconnect \(device.name)")
            refreshDevices()
        }
    }

    /// Undo a drop: page the device again now (it must still be on and in range).
    func reconnectNow(_ address: String) {
        let key = normalizeAddress(address)
        let name = recentDrops[key]?.name ?? devices.first { $0.address == key }?.name ?? address
        Task {
            let ok = await bluetooth.reconnect(key)
            addEvent(ok ? .reconnect : .error, ok ? "Reconnected \(name) (manual)" : "Could not reconnect \(name), is it switched on?",
                     address: key)
            if ok { recentDrops.removeValue(forKey: key) }
            refreshDevices()
        }
    }

    func setNotifyOnDisconnect(_ on: Bool) {
        config.notifyOnDisconnect = on
        save()
        if on { Notifier.requestAuthorization() }
    }

    /// Plain text for bug reports: version, what Unpair sees now, and the activity log with details.
    func diagnostics() -> String {
        let info = Bundle.main.infoDictionary
        var lines = ["Unpair \(info?["CFBundleShortVersionString"] as? String ?? "dev") (\(info?["CFBundleVersion"] as? String ?? "0")), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"]
        if let s = lastSignals { lines.append("Now: " + s.summary(for: "")) }
        for d in devices {
            let rule = isManaged(d) ? managedDevice(for: d).rule.summary(for: d.kind) : "not managed"
            lines.append("Device: \(d.name) [\(d.kind.rawValue)\(d.isLowEnergyOnly ? ", BLE" : "")] \(d.isConnected ? "connected" : "off") – \(rule)")
        }
        let f = ISO8601DateFormatter()
        for e in activity.events {
            lines.append("\(f.string(from: e.date)) \(e.kind.rawValue): \(e.message)" + (e.details.map { " [\($0)]" } ?? ""))
        }
        return lines.joined(separator: "\n")
    }

    func pause(for interval: TimeInterval) {
        pause(until: Date().addingTimeInterval(interval))
    }

    func pause(until date: Date) {
        config.pausedUntil = date
        addEvent(.info, "Paused \(Self.untilText(date))")
        save()
        scheduleResumeCheck(at: date)
    }

    func resume() {
        config.pausedUntil = nil
        addEvent(.info, "Resumed")
        save()
    }

    func pause(_ d: DeviceSnapshot, until date: Date?) {
        var md = managedDevice(for: d)
        md.pausedUntil = date
        config.devices[d.address] = md
        addEvent(.info, date.map { "Leaving \(d.name) alone \(Self.untilText($0))" } ?? "Rules apply to \(d.name) again")
        save()
        if let date { scheduleResumeCheck(at: date) }
    }

    func pausedUntil(_ d: DeviceSnapshot) -> Date? {
        guard let until = config.devices[d.address]?.pausedUntil, until > Date() else { return nil }
        return until
    }

    /// "until 08:00", "until Tue 08:00" or "until you resume".
    static func untilText(_ date: Date) -> String {
        if date >= AppConfig.indefinitely { return "until you resume" }
        if Calendar.current.isDateInToday(date) { return "until \(timeFormatter.string(from: date))" }
        return "until \(dayTimeFormatter.string(from: date))"
    }

    static let dayTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEE jj:mm")
        return f
    }()

    /// Run a check right when a pause ends, so the icon and the rules do not wait for the next timer tick.
    private func scheduleResumeCheck(at date: Date) {
        let delay = date.timeIntervalSinceNow
        guard delay > 0, delay < 7 * 86_400 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 1) { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    // MARK: Config editing

    func managedDevice(for d: DeviceSnapshot) -> ManagedDevice {
        config.devices[d.address] ?? ManagedDevice(address: d.address, name: d.name, kind: d.kind, managed: false)
    }

    func isManaged(_ d: DeviceSnapshot) -> Bool { config.devices[d.address]?.managed ?? false }

    func setManaged(_ d: DeviceSnapshot, _ managed: Bool) {
        guard !d.isLowEnergyOnly || !managed else { return }
        var md = managedDevice(for: d)
        md.managed = managed
        config.devices[d.address] = md
        // Say what will happen, so switching a device on is never a silent surprise.
        addEvent(.info, managed ? "Managing \(d.name): \(md.rule.summary(for: d.kind, hasLid: hasLid))" : "Stopped managing \(d.name)")
        save()
    }

    func setRule(_ d: DeviceSnapshot, _ rule: DeviceRule) {
        var md = managedDevice(for: d)
        md.rule = rule.sanitized(for: d.kind)
        config.devices[d.address] = md
        save()
    }

    /// Settings kept for devices that are no longer paired.
    var stalePairings: [ManagedDevice] {
        guard bluetoothAccess == .allowed else { return [] }
        let paired = Set(devices.map(\.address))
        return config.devices.values.filter { !paired.contains($0.address) }.sorted { $0.name < $1.name }
    }

    func forget(_ address: String) {
        guard let md = config.devices.removeValue(forKey: normalizeAddress(address)) else { return }
        addEvent(.info, "Forgot \(md.name)")
        save()
    }

    var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(version) (\(build))"
    }

    /// Stop (or start again) counting an app's open audio stream as "playing" on this device.
    func setAudioApp(_ key: String, ignored: Bool, for d: DeviceSnapshot) {
        var rule = managedDevice(for: d).rule
        rule.ignoredAudioApps.removeAll { $0 == key }
        if ignored { rule.ignoredAudioApps.append(key) }
        setRule(d, rule)
        tick()
    }

    func applyPreset(_ d: DeviceSnapshot, _ preset: RulePreset) {
        setRule(d, DeviceRule.preset(preset))
    }

    private func save() {
        // The original config could not be backed up: keep it rather than overwrite it with defaults.
        if let problem = configProblem, problem.backup == nil {
            addEvent(.error, "Settings not saved: the unreadable settings file is kept as is")
            return
        }
        do { try store.save(config) } catch { addEvent(.error, "Could not save settings: \(error.localizedDescription)") }
    }

    func addEvent(_ kind: ActivityEvent.Kind, _ message: String, address: String? = nil, details: String? = nil) {
        log.notice("\(message, privacy: .public)")
        activity.append(ActivityEvent(date: Date(), kind: kind, message: message, address: address, details: details))
        try? store.save(activity)
    }

    func clearActivity() {
        activity.clear()
        try? store.save(activity)
    }

    // MARK: Launch at login

    /// SMAppService login items are only offered from /Applications or ~/Applications, so the
    /// registration does not point at a build folder or the Homebrew Cellar.
    var isInApplicationsFolder: Bool {
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        return path.hasPrefix("/Applications/") || path.hasPrefix(userApps + "/")
    }

    func refreshLoginItem() {
        loginItemStatus = SMAppService.mainApp.status
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            launchAtLoginError = nil
        } catch {
            launchAtLoginError = error.localizedDescription
        }
        refreshLoginItem()
        if loginItemStatus == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()
}
