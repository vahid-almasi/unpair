import Foundation

/// A snapshot of machine state, gathered by the app and injected into the engine.
public struct SystemSignals: Equatable, Sendable {
    public var now: Date
    /// Seconds since the last keyboard, mouse or trackpad event.
    public var userIdleSeconds: TimeInterval
    /// Fallback audio signal: true while the default output device is running.
    /// Used for a device only when its own audio device could not be found.
    public var audioPlaying: Bool
    /// Per device (normalized address): is the device's own CoreAudio output running in some process.
    public var deviceAudioRunning: [String: Bool]
    public var lidClosed: Bool
    public var screenLocked: Bool
    /// Local minute of the day (0...1439), used for time windows.
    public var minuteOfDay: Int
    /// A usable keyboard that is not Bluetooth: built in (unless the lid is shut in clamshell mode), or wired.
    public var otherKeyboardAvailable: Bool
    /// A usable pointing device that is not Bluetooth: built-in trackpad (unless in clamshell mode), or wired.
    public var otherPointerAvailable: Bool
    /// All displays are asleep.
    public var displayAsleep: Bool

    public init(now: Date, userIdleSeconds: TimeInterval, audioPlaying: Bool, deviceAudioRunning: [String: Bool] = [:],
                lidClosed: Bool, screenLocked: Bool, minuteOfDay: Int,
                otherKeyboardAvailable: Bool = true, otherPointerAvailable: Bool = true, displayAsleep: Bool = false) {
        self.now = now
        self.userIdleSeconds = userIdleSeconds
        self.audioPlaying = audioPlaying
        self.deviceAudioRunning = deviceAudioRunning
        self.lidClosed = lidClosed
        self.screenLocked = screenLocked
        self.minuteOfDay = minuteOfDay
        self.otherKeyboardAvailable = otherKeyboardAvailable
        self.otherPointerAvailable = otherPointerAvailable
        self.displayAsleep = displayAsleep
    }

    /// One line for the activity log: what the rule engine saw.
    public func summary(for address: String) -> String {
        let audio = deviceAudioRunning[normalizeAddress(address)].map { $0 ? "audio playing" : "audio silent" }
            ?? (audioPlaying ? "default output playing" : "default output silent")
        return "idle \(Int(userIdleSeconds / 60)) min · \(audio) · lid \(lidClosed ? "closed" : "open") · "
            + (screenLocked ? "locked" : "unlocked") + (displayAsleep ? " · display asleep" : "")
    }

    /// Audio state for one device: its own output if known, else the fallback.
    public func audioRunning(for address: String) -> Bool {
        deviceAudioRunning[normalizeAddress(address)] ?? audioPlaying
    }
}

/// What the app currently sees for one paired device.
public struct DeviceSnapshot: Equatable, Sendable, Identifiable {
    public var address: String
    public var name: String
    public var kind: DeviceKind
    public var isConnected: Bool
    /// Bluetooth Low Energy only devices are shown but never acted on.
    public var isLowEnergyOnly: Bool
    /// For input devices: keyboard, pointer or both, when the Class of Device says so.
    public var inputRole: InputRole?
    public var id: String { address }

    public init(address: String, name: String, kind: DeviceKind, isConnected: Bool, isLowEnergyOnly: Bool = false,
                inputRole: InputRole? = nil) {
        self.address = normalizeAddress(address)
        self.name = name
        self.kind = kind
        self.isConnected = isConnected
        self.isLowEnergyOnly = isLowEnergyOnly
        self.inputRole = inputRole
    }
}

public enum EngineAction: Equatable, Sendable {
    /// Disconnect the device. When `muteOutput` is set, mute before and again shortly after
    /// so the Mac speakers stay silent once audio falls back to them.
    case disconnect(address: String, name: String, muteOutput: Bool, reason: String)
    /// Mute without disconnecting (rule has mute but not disconnect).
    case mute(address: String, name: String, reason: String)
    /// Unpair muted the Mac for this device and the user is back (or the device reconnected):
    /// put the previous mute state back.
    case restoreMute(address: String, name: String)
    case reconnect(address: String, name: String, reason: String)
    /// The rule fired, but this is the last keyboard or pointer the user could unlock the Mac with.
    case keptForSafety(address: String, name: String, reason: String)
    /// The device keeps coming back while the user is away; Unpair leaves it alone until they return.
    case gaveUp(address: String, name: String, drops: Int)
}

public struct RuleEvaluation: Equatable, Sendable {
    public var fires: Bool
    /// Human readable reasons for the triggers that held, e.g. ["idle 6 min", "silent 5 min"].
    public var reasons: [String]
}

/// Stateful but deterministic rule engine. All inputs (time, signals, devices, config) are injected.
public struct RuleEngine: Sendable {
    /// Minimum time between two disconnects of the same device while it stays connected.
    /// Doubles after every attempt that left the device connected, up to `maxCooldown`.
    public var cooldown: TimeInterval = 120
    public var maxCooldown: TimeInterval = 1800
    /// Drops of one device while the user is away before Unpair stops (a device that reconnects by itself).
    public var maxDropsWhileAway = 3
    /// Input more recent than this means the user is at the Mac; resets the counters above.
    public var userActiveIdleSeconds: TimeInterval = 60
    /// After Unpair dropped a device, a new connection (usually the user powering it on) is left alone this long.
    public var reconnectGrace: TimeInterval = 600

    public private(set) var lastAudioAt: [String: Date] = [:]
    public private(set) var connectedSince: [String: Date] = [:]
    public private(set) var lastFiredAt: [String: Date] = [:]
    /// When Unpair last disconnected each device.
    public private(set) var droppedAt: [String: Date] = [:]
    /// When Unpair muted the Mac for each device. The mute is restored when the device reconnects, or on
    /// the first input after the mute (screen unlocked): the user is back, even if the device never is.
    public private(set) var mutedAt: [String: Date] = [:]
    /// Devices Unpair muted the Mac for.
    public var mutedFor: Set<String> { Set(mutedAt.keys) }
    /// Devices we disconnected because of lid/lock, eligible for reconnect on unlock.
    public private(set) var awaitingReconnect: Set<String> = []
    /// Devices whose rule currently holds; mute-only rules act once per episode.
    public private(set) var firingEpisode: Set<String> = []
    /// Input devices kept connected for safety in the current episode (reported once).
    public private(set) var keptForSafety: Set<String> = []
    /// Disconnects of each device since the user was last active.
    public private(set) var dropsWhileAway: [String: Int] = [:]
    /// Devices Unpair gave up on until the user is active again.
    public private(set) var gaveUpOn: Set<String> = []
    /// Disconnect attempts in a row that left the device connected.
    public private(set) var failedAttempts: [String: Int] = [:]
    private var wasLockedOrClosed = false

    public init() {}

    /// Mutes that outlived the previous run (quit, crash, update): restore them like any other.
    /// `now` is the launch time: input after it counts as the user being back.
    public mutating func adoptMuted(_ addresses: Set<String>, at now: Date) {
        for a in addresses.map(normalizeAddress) where mutedAt[a] == nil { mutedAt[a] = now }
    }

    /// The user unmuted from the UI: nothing left to restore.
    public mutating func forgetMuted() {
        mutedAt.removeAll()
    }

    /// The Mac slept, or this login session was in the background: wall-clock time jumped without any
    /// samples. Restart every silence window from `now` so nothing looks "silent for 8 hours" right after
    /// wake. Lock state is kept: an unlock after wake still reconnects devices dropped on lock.
    public mutating func resumeAfterGap(at now: Date) {
        for address in connectedSince.keys { connectedSince[address] = now }
        lastAudioAt.removeAll()
    }

    /// Seconds without audio on a device, counted from the later of its last audio and its connection time.
    /// Every sample in that span was silent, so the device stayed quiet for the whole window.
    public func silentSeconds(for address: String, now: Date) -> TimeInterval {
        let a = normalizeAddress(address)
        let since = connectedSince[a] ?? now
        let start = max(since, lastAudioAt[a] ?? since)
        return max(0, now.timeIntervalSince(start))
    }

    /// True while a device that connected again after Unpair dropped it is inside its grace period.
    public func inReconnectGrace(_ address: String, now: Date) -> Bool {
        let a = normalizeAddress(address)
        guard let dropped = droppedAt[a], let since = connectedSince[a], since > dropped else { return false }
        return now.timeIntervalSince(since) < reconnectGrace
    }

    /// Returns "keyboard" or "pointing device" when disconnecting `device` would leave the Mac without one:
    /// nothing built in or wired is usable, and no other connected Bluetooth device (that is not being
    /// dropped in the same check) provides it. Nil when it is safe.
    public static func wouldStrand(_ device: DeviceSnapshot, signals s: SystemSignals, devices: [DeviceSnapshot],
                                   dropping: Set<String>) -> String? {
        guard device.kind == .input, let role = device.inputRole else { return nil }
        let others = devices.filter { $0.address != device.address && $0.isConnected && !dropping.contains($0.address) }
            .compactMap(\.inputRole)
        if role.isKeyboard && !s.otherKeyboardAvailable && !others.contains(where: \.isKeyboard) { return "keyboard" }
        if role.isPointer && !s.otherPointerAvailable && !others.contains(where: \.isPointer) { return "pointing device" }
        return nil
    }

    /// Wait before retrying a disconnect that left the device connected.
    public func retryDelay(_ address: String) -> TimeInterval {
        let failures = failedAttempts[normalizeAddress(address), default: 0]
        return min(maxCooldown, cooldown * pow(2, Double(failures)))
    }

    /// Pure evaluation of a single rule. `audioRunning` is the device's own audio state (defaults to the fallback).
    public static func evaluate(rule raw: DeviceRule, kind: DeviceKind, signals s: SystemSignals,
                                silentSeconds: TimeInterval, audioRunning: Bool? = nil) -> RuleEvaluation {
        let rule = raw.sanitized(for: kind)
        if let window = rule.timeWindow, !window.contains(minuteOfDay: s.minuteOfDay) {
            return RuleEvaluation(fires: false, reasons: [])
        }
        let running = audioRunning ?? s.audioPlaying
        let limit = TimeInterval(rule.idleMinutes * 60)
        var results: [(Bool, String)] = []
        if rule.triggers.macIdle {
            results.append((s.userIdleSeconds >= limit, "idle \(Int(s.userIdleSeconds / 60)) min"))
        }
        if rule.triggers.noAudio {
            results.append((!running && silentSeconds >= limit, "silent \(Int(silentSeconds / 60)) min"))
        }
        if rule.triggers.displayAsleep {
            results.append((s.displayAsleep, "display asleep"))
        }
        if rule.triggers.lidClosed {
            results.append((s.lidClosed, "lid closed"))
        }
        if rule.triggers.screenLocked {
            results.append((s.screenLocked, "screen locked"))
        }
        guard !results.isEmpty else { return RuleEvaluation(fires: false, reasons: []) }
        let fires: Bool
        switch rule.match {
        case .all: fires = results.allSatisfy { $0.0 }
        case .any: fires = results.contains { $0.0 }
        }
        let reasons = fires ? results.filter { $0.0 }.map { $0.1 } : []
        return RuleEvaluation(fires: fires, reasons: reasons)
    }

    /// Advances the engine by one check and returns the actions to perform.
    public mutating func tick(signals s: SystemSignals, devices: [DeviceSnapshot], config: AppConfig) -> [EngineAction] {
        var actions: [EngineAction] = []
        let names = Dictionary(devices.map { ($0.address, $0.name) }, uniquingKeysWith: { first, _ in first })

        // Track connection times and per-device audio; forget devices that went away.
        var connectedNow = Set<String>()
        var restore = Set<String>()
        for d in devices where d.isConnected {
            connectedNow.insert(d.address)
            if connectedSince[d.address] == nil {
                connectedSince[d.address] = s.now
                if mutedAt[d.address] != nil { restore.insert(d.address) }
            }
            awaitingReconnect.remove(d.address)
            if s.audioRunning(for: d.address) { lastAudioAt[d.address] = s.now }
        }
        for address in Array(connectedSince.keys) where !connectedNow.contains(address) {
            connectedSince[address] = nil
            lastFiredAt[address] = nil
            lastAudioAt[address] = nil
            firingEpisode.remove(address)
            keptForSafety.remove(address)
            failedAttempts[address] = nil
        }
        // The user is at the Mac: every device gets a fresh start.
        if s.userIdleSeconds < userActiveIdleSeconds {
            dropsWhileAway.removeAll()
            gaveUpOn.removeAll()
            failedAttempts.removeAll()
        }

        // Input after a mute means the user is back at the Mac: undo it, even if the device never returns.
        // A mute made while the user was still active (a silent-only or lock rule) waits for the next input.
        if !s.screenLocked {
            let lastInput = s.now.addingTimeInterval(-s.userIdleSeconds)
            for (address, at) in mutedAt where lastInput > at { restore.insert(address) }
        }
        for address in restore.sorted() {
            mutedAt[address] = nil
            actions.append(.restoreMute(address: address, name: names[address] ?? address))
        }

        let lockedOrClosed = s.screenLocked || s.lidClosed
        let justUnlocked = wasLockedOrClosed && !lockedOrClosed
        wasLockedOrClosed = lockedOrClosed

        if justUnlocked {
            for d in devices where awaitingReconnect.contains(d.address) && !d.isConnected {
                guard let md = config.device(d.address), md.managed, md.rule.reconnectOnUnlock else { continue }
                actions.append(.reconnect(address: d.address, name: d.name, reason: "unlocked"))
            }
            awaitingReconnect.removeAll()
        }

        if config.isPaused(at: s.now) { return actions }

        var dropping = Set<String>()
        for d in devices where d.isConnected && !d.isLowEnergyOnly {
            guard let md = config.device(d.address), md.managed else { continue }
            if let until = md.pausedUntil, until > s.now { continue }
            let rule = md.rule.sanitized(for: d.kind)
            guard rule.disconnect || rule.muteOutput else { continue }
            let eval = RuleEngine.evaluate(rule: rule, kind: d.kind, signals: s,
                                           silentSeconds: silentSeconds(for: d.address, now: s.now),
                                           audioRunning: s.audioRunning(for: d.address))
            guard eval.fires else {
                firingEpisode.remove(d.address)
                keptForSafety.remove(d.address)
                continue
            }
            // Manual power-on wins: leave a device we dropped alone for a while after it comes back.
            if inReconnectGrace(d.address, now: s.now) { continue }
            let alreadyFiring = firingEpisode.contains(d.address)
            firingEpisode.insert(d.address)
            if !rule.disconnect && alreadyFiring { continue }
            if gaveUpOn.contains(d.address) { continue }
            // Still connected after an earlier attempt: retry with a doubling wait.
            let isRetry = lastFiredAt[d.address] != nil
            if let last = lastFiredAt[d.address] {
                let waited = s.now.timeIntervalSince(last)
                if waited < retryDelay(d.address) { continue }
                if rule.disconnect { failedAttempts[d.address, default: 0] += 1 }
            }
            // A fresh connection after earlier drops: the device came back by itself (or was turned on while the
            // user is still away). After a few rounds, stop instead of fighting it all night.
            if rule.disconnect && !isRetry && dropsWhileAway[d.address, default: 0] >= maxDropsWhileAway {
                gaveUpOn.insert(d.address)
                actions.append(.gaveUp(address: d.address, name: d.name, drops: dropsWhileAway[d.address, default: 0]))
                continue
            }
            let reason = eval.reasons.joined(separator: ", ")
            lastFiredAt[d.address] = s.now
            if rule.disconnect, let missing = RuleEngine.wouldStrand(d, signals: s, devices: devices, dropping: dropping) {
                // Never take away the last keyboard or pointer: the user needs one to unlock the Mac.
                lastFiredAt[d.address] = nil
                if keptForSafety.insert(d.address).inserted {
                    actions.append(.keptForSafety(address: d.address, name: d.name,
                                                  reason: "no other \(missing) to unlock the Mac with"))
                }
                continue
            }
            if rule.disconnect {
                dropping.insert(d.address)
                if !isRetry { dropsWhileAway[d.address, default: 0] += 1 }
                droppedAt[d.address] = s.now
                if rule.muteOutput { mutedAt[d.address] = s.now }
                actions.append(.disconnect(address: d.address, name: d.name, muteOutput: rule.muteOutput, reason: reason))
                if rule.reconnectOnUnlock && lockedOrClosed { awaitingReconnect.insert(d.address) }
            } else {
                mutedAt[d.address] = s.now
                actions.append(.mute(address: d.address, name: d.name, reason: reason))
            }
        }
        return actions
    }
}
