import Foundation

/// Broad category of a Bluetooth device. Decides which triggers and actions make sense.
public enum DeviceKind: String, Codable, Sendable, CaseIterable {
    case audio
    case input
    case other

    /// Classifies a device from its Bluetooth Class of Device value.
    /// Major class lives in bits 8...12: 0x04 is Audio/Video, 0x05 is Peripheral (keyboard, mouse, gamepad).
    public static func from(classOfDevice cod: UInt32) -> DeviceKind {
        switch (cod >> 8) & 0x1F {
        case 0x04: return .audio
        case 0x05: return .input
        default: return .other
        }
    }

    /// Classic Bluetooth devices always report a Class of Device. A paired device with none is almost
    /// certainly Bluetooth Low Energy only, where `closeConnection()` is unreliable, so Unpair leaves it alone.
    public static func isLikelyLowEnergyOnly(classOfDevice cod: UInt32) -> Bool {
        cod == 0
    }

    public var displayName: String {
        switch self {
        case .audio: return "Audio"
        case .input: return "Input device"
        case .other: return "Other"
        }
    }
}

/// What an input device provides, from the minor class bits 6...7 of a Peripheral Class of Device.
/// Used to make sure a Mac is never left without a keyboard or a pointer.
public enum InputRole: String, Codable, Sendable {
    case keyboard
    case pointer
    /// Keyboard with a built-in pointing device.
    case both

    public static func from(classOfDevice cod: UInt32) -> InputRole? {
        guard DeviceKind.from(classOfDevice: cod) == .input else { return nil }
        switch (cod >> 6) & 0x3 {
        case 1: return .keyboard
        case 2: return .pointer
        case 3: return .both
        default: return nil // gamepads, remotes, card readers: not needed to unlock the Mac
        }
    }

    public var isKeyboard: Bool { self != .pointer }
    public var isPointer: Bool { self != .keyboard }
}

/// Normalizes a Bluetooth address to lowercase, dash separated ("38-18-4c-e9-eb-2c").
public func normalizeAddress(_ address: String) -> String {
    address.lowercased().replacingOccurrences(of: ":", with: "-")
}

/// A daily time window in minutes since midnight. Wraps past midnight when end < start.
public struct TimeWindow: Codable, Equatable, Sendable {
    public var startMinute: Int
    public var endMinute: Int

    public init(startMinute: Int, endMinute: Int) {
        self.startMinute = startMinute
        self.endMinute = endMinute
    }

    /// Start equal to end means the whole day.
    public var isAllDay: Bool { startMinute == endMinute }

    public func contains(minuteOfDay m: Int) -> Bool {
        if startMinute == endMinute { return true }
        if startMinute < endMinute { return m >= startMinute && m < endMinute }
        return m >= startMinute || m < endMinute
    }

    public static func label(_ minute: Int) -> String {
        String(format: "%02d:%02d", minute / 60, minute % 60)
    }
}

/// How enabled triggers combine.
public enum TriggerMatch: String, Codable, Sendable, CaseIterable {
    /// Every enabled trigger must hold (default for headphones: idle AND silent).
    case all
    /// Any enabled trigger is enough (default for input devices: lid closed OR screen locked).
    case any
}

public struct Triggers: Codable, Equatable, Sendable {
    public var macIdle: Bool
    public var noAudio: Bool
    public var lidClosed: Bool
    public var screenLocked: Bool
    /// The displays went to sleep (Energy settings): the strongest "nobody is here" signal on a Mac
    /// that never sleeps, and not reset by background jobs.
    public var displayAsleep: Bool

    public init(macIdle: Bool = false, noAudio: Bool = false, lidClosed: Bool = false, screenLocked: Bool = false,
                displayAsleep: Bool = false) {
        self.macIdle = macIdle
        self.noAudio = noAudio
        self.lidClosed = lidClosed
        self.screenLocked = screenLocked
        self.displayAsleep = displayAsleep
    }

    public var isEmpty: Bool { !(macIdle || noAudio || lidClosed || screenLocked || displayAsleep) }

    // Tolerant decoding: a trigger added in a later version must not make older files unreadable.
    enum CodingKeys: String, CodingKey { case macIdle, noAudio, lidClosed, screenLocked, displayAsleep }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        macIdle = try c.decodeIfPresent(Bool.self, forKey: .macIdle) ?? false
        noAudio = try c.decodeIfPresent(Bool.self, forKey: .noAudio) ?? false
        lidClosed = try c.decodeIfPresent(Bool.self, forKey: .lidClosed) ?? false
        screenLocked = try c.decodeIfPresent(Bool.self, forKey: .screenLocked) ?? false
        displayAsleep = try c.decodeIfPresent(Bool.self, forKey: .displayAsleep) ?? false
    }
}

public enum RulePreset: String, Codable, Sendable, CaseIterable {
    case audio
    case input
    case other

    public var displayName: String {
        switch self {
        case .audio: return "Headphones / Speakers"
        case .input: return "Keyboard / Mouse / Trackpad"
        case .other: return "Other device"
        }
    }

    public static func `default`(for kind: DeviceKind) -> RulePreset {
        switch kind {
        case .audio: return .audio
        case .input: return .input
        case .other: return .other
        }
    }
}

public struct DeviceRule: Codable, Equatable, Sendable {
    public static let idleChoices = [5, 10, 15, 30, 60, 120]

    public var triggers: Triggers
    public var match: TriggerMatch
    /// Threshold for the "Mac idle" and "no audio" triggers.
    public var idleMinutes: Int
    /// When set, the rule only fires inside this window.
    public var timeWindow: TimeWindow?
    public var disconnect: Bool
    public var muteOutput: Bool
    public var reconnectOnUnlock: Bool
    /// Apps (bundle id, or process name for tools) whose open audio stream does not count as "audio
    /// playing" for this device: browsers, call apps and audio utilities keep streams open while silent.
    public var ignoredAudioApps: [String] = []

    public init(
        triggers: Triggers,
        match: TriggerMatch = .all,
        idleMinutes: Int = 5,
        timeWindow: TimeWindow? = nil,
        disconnect: Bool = true,
        muteOutput: Bool = false,
        reconnectOnUnlock: Bool = false
    ) {
        self.triggers = triggers
        self.match = match
        self.idleMinutes = idleMinutes
        self.timeWindow = timeWindow
        self.disconnect = disconnect
        self.muteOutput = muteOutput
        self.reconnectOnUnlock = reconnectOnUnlock
    }

    public static func preset(_ preset: RulePreset) -> DeviceRule {
        switch preset {
        case .audio:
            // Muting is opt-in: Unpair should never leave the Mac muted unexpectedly.
            return DeviceRule(triggers: Triggers(macIdle: true, noAudio: true), match: .all,
                              idleMinutes: 5, disconnect: true, muteOutput: false)
        case .input:
            return DeviceRule(triggers: Triggers(lidClosed: true, screenLocked: true), match: .any,
                              disconnect: true, reconnectOnUnlock: true)
        case .other:
            return DeviceRule(triggers: Triggers(macIdle: true), match: .all, idleMinutes: 15, disconnect: true)
        }
    }

    public static func defaultRule(for kind: DeviceKind) -> DeviceRule {
        preset(.default(for: kind))
    }

    /// Removes options that are unsafe or meaningless for the device kind.
    /// Input devices never use the idle trigger (you could not wake the Mac with them),
    /// and only audio devices get "no audio" or "mute".
    public func sanitized(for kind: DeviceKind) -> DeviceRule {
        var r = self
        if kind != .audio {
            r.triggers.noAudio = false
            r.muteOutput = false
        }
        if kind == .input {
            // Like idle: the keyboard and mouse are what wakes the display again.
            r.triggers.macIdle = false
            r.triggers.displayAsleep = false
        }
        if !r.triggers.lidClosed && !r.triggers.screenLocked {
            r.reconnectOnUnlock = false
        }
        r.idleMinutes = max(1, r.idleMinutes)
        return r
    }

    /// Short human summary, e.g. "Idle and silent 5 min: disconnect, mute".
    /// `hasLid: false` (desktops) leaves out the lid trigger, which can never hold there.
    public func summary(for kind: DeviceKind, hasLid: Bool = true) -> String {
        var r = sanitized(for: kind)
        if !hasLid { r.triggers.lidClosed = false }
        var parts: [String] = []
        // "Idle and silent" is only true when every trigger must hold; with "any" each one fires on its own.
        if r.triggers.macIdle && r.triggers.noAudio && r.match == .all { parts.append("Idle and silent \(r.idleMinutes) min") }
        else {
            if r.triggers.macIdle { parts.append("idle \(r.idleMinutes) min") }
            if r.triggers.noAudio { parts.append("silent \(r.idleMinutes) min") }
        }
        if r.triggers.displayAsleep { parts.append("display asleep") }
        if r.triggers.lidClosed { parts.append("lid closed") }
        if r.triggers.screenLocked { parts.append("locked") }
        guard !parts.isEmpty else { return "No triggers" }
        var when = parts.joined(separator: r.match == .all ? " and " : " or ")
        when = when.prefix(1).uppercased() + when.dropFirst()
        if let w = r.timeWindow, !w.isAllDay { when += " (\(TimeWindow.label(w.startMinute)) to \(TimeWindow.label(w.endMinute)))" }
        var then: [String] = []
        if r.disconnect { then.append("disconnect") }
        if r.muteOutput { then.append("mute") }
        return then.isEmpty ? "\(when): does nothing" : "\(when): \(then.joined(separator: ", "))"
    }

    /// The rule has no action, so it never changes anything.
    public var doesNothing: Bool { !disconnect && !muteOutput }

    /// An audio rule that can fire while audio is playing on the device: idle alone, or idle OR silent.
    public func canFireDuringPlayback(for kind: DeviceKind) -> Bool {
        let r = sanitized(for: kind)
        guard kind == .audio, r.triggers.macIdle else { return false }
        return !r.triggers.noAudio || r.match == .any
    }

    // Tolerant decoding so older config files keep loading as fields are added.
    enum CodingKeys: String, CodingKey {
        case triggers, match, idleMinutes, timeWindow, disconnect, muteOutput, reconnectOnUnlock, ignoredAudioApps
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        triggers = try c.decodeIfPresent(Triggers.self, forKey: .triggers) ?? Triggers()
        // An unknown value (written by a newer version) falls back to the default instead of failing.
        match = (try? c.decodeIfPresent(TriggerMatch.self, forKey: .match)) ?? .all
        idleMinutes = try c.decodeIfPresent(Int.self, forKey: .idleMinutes) ?? 5
        timeWindow = try? c.decodeIfPresent(TimeWindow.self, forKey: .timeWindow)
        disconnect = try c.decodeIfPresent(Bool.self, forKey: .disconnect) ?? true
        muteOutput = try c.decodeIfPresent(Bool.self, forKey: .muteOutput) ?? false
        reconnectOnUnlock = try c.decodeIfPresent(Bool.self, forKey: .reconnectOnUnlock) ?? false
        ignoredAudioApps = try c.decodeIfPresent([String].self, forKey: .ignoredAudioApps) ?? []
    }
}

/// A device the user has configured. Kept even when it is managed = false so the rule survives toggling.
public struct ManagedDevice: Codable, Equatable, Sendable {
    public var address: String
    public var name: String
    public var kind: DeviceKind
    public var managed: Bool
    public var rule: DeviceRule
    /// "Leave this device alone until": a pause for one device only. Optional, so older files still load.
    public var pausedUntil: Date?

    public init(address: String, name: String, kind: DeviceKind, managed: Bool, rule: DeviceRule? = nil) {
        self.address = normalizeAddress(address)
        self.name = name
        self.kind = kind
        self.managed = managed
        self.rule = (rule ?? DeviceRule.defaultRule(for: kind)).sanitized(for: kind)
    }

    enum CodingKeys: String, CodingKey { case address, name, kind, managed, rule, pausedUntil }

    /// Only the address is required. An unknown kind becomes `.other` (refreshed from the live device
    /// on the next check) and a missing or unreadable rule falls back to the default for the kind.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let address = try c.decode(String.self, forKey: .address)
        let kind = (try? c.decodeIfPresent(DeviceKind.self, forKey: .kind)) ?? .other
        self.init(address: address,
                  name: (try? c.decodeIfPresent(String.self, forKey: .name)) ?? address,
                  kind: kind,
                  managed: (try? c.decodeIfPresent(Bool.self, forKey: .managed)) ?? false,
                  rule: try? c.decodeIfPresent(DeviceRule.self, forKey: .rule))
        self.pausedUntil = try? c.decodeIfPresent(Date.self, forKey: .pausedUntil)
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    /// Keyed by normalized address.
    public var devices: [String: ManagedDevice]
    public var pausedUntil: Date?
    public var checkIntervalSeconds: Double
    /// Post a notification (with Reconnect) whenever a rule disconnects a device.
    public var notifyOnDisconnect: Bool

    public init(devices: [String: ManagedDevice] = [:], pausedUntil: Date? = nil, checkIntervalSeconds: Double = 30,
                notifyOnDisconnect: Bool = false) {
        self.version = AppConfig.currentVersion
        self.devices = devices
        self.pausedUntil = pausedUntil
        self.checkIntervalSeconds = checkIntervalSeconds
        self.notifyOnDisconnect = notifyOnDisconnect
    }

    public func isPaused(at now: Date) -> Bool {
        guard let until = pausedUntil else { return false }
        return until > now
    }

    /// Paused globally or for this device.
    public func isPaused(_ address: String, at now: Date) -> Bool {
        if isPaused(at: now) { return true }
        guard let until = device(address)?.pausedUntil else { return false }
        return until > now
    }

    /// Stands for "until I resume": far enough away to never expire, and still a plain date in JSON.
    public static let indefinitely = Date(timeIntervalSince1970: 32_503_680_000) // year 3000

    /// The next `hour`:00 local time after `now` (tomorrow if that hour has passed today).
    public static func next(hour: Int, after now: Date, calendar: Calendar = .current) -> Date {
        let today = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: now) ?? now
        return today > now ? today : calendar.date(byAdding: .day, value: 1, to: today) ?? today
    }

    public func device(_ address: String) -> ManagedDevice? {
        devices[normalizeAddress(address)]
    }

    enum CodingKeys: String, CodingKey { case version, devices, pausedUntil, checkIntervalSeconds, notifyOnDisconnect }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? AppConfig.currentVersion
        // Decode devices one by one so a single unreadable entry does not drop the others.
        let lossy = (try? c.decodeIfPresent([String: LossyDevice].self, forKey: .devices)) ?? [:]
        var devices: [String: ManagedDevice] = [:]
        for case let device? in lossy.values.map(\.device) { devices[device.address] = device }
        self.devices = devices
        pausedUntil = try? c.decodeIfPresent(Date.self, forKey: .pausedUntil)
        checkIntervalSeconds = (try? c.decodeIfPresent(Double.self, forKey: .checkIntervalSeconds)) ?? 30
        notifyOnDisconnect = (try? c.decodeIfPresent(Bool.self, forKey: .notifyOnDisconnect)) ?? false
    }
}

/// Wraps one device entry so a decoding failure becomes nil instead of failing the whole dictionary.
private struct LossyDevice: Decodable {
    let device: ManagedDevice?

    init(from decoder: Decoder) throws {
        device = try? ManagedDevice(from: decoder)
    }
}
