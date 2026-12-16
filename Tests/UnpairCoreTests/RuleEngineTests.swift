import Foundation
import Testing
@testable import UnpairCore

let xm3 = "38-18-4c-e9-eb-2c"
let keyboard = "aa-bb-cc-dd-ee-ff"
let t0 = Date(timeIntervalSince1970: 1_800_000_000)

func signals(at seconds: TimeInterval, idle: TimeInterval = 0, audio: Bool = false, lid: Bool = false,
             locked: Bool = false, minute: Int = 12 * 60) -> SystemSignals {
    SystemSignals(now: t0.addingTimeInterval(seconds), userIdleSeconds: idle, audioPlaying: audio,
                  lidClosed: lid, screenLocked: locked, minuteOfDay: minute)
}

func headphones(connected: Bool = true) -> DeviceSnapshot {
    DeviceSnapshot(address: xm3, name: "Wahid WH-1000XM3", kind: .audio, isConnected: connected)
}

func keyboardDevice(connected: Bool = true) -> DeviceSnapshot {
    DeviceSnapshot(address: keyboard, name: "Keyboard", kind: .input, isConnected: connected)
}

func config(_ devices: ManagedDevice..., pausedUntil: Date? = nil) -> AppConfig {
    var c = AppConfig(pausedUntil: pausedUntil)
    for d in devices { c.devices[d.address] = d }
    return c
}

func managedHeadphones(_ rule: DeviceRule? = nil, managed: Bool = true) -> ManagedDevice {
    ManagedDevice(address: xm3, name: "Wahid WH-1000XM3", kind: .audio, managed: managed, rule: rule)
}

@Suite("Device classification")
struct ClassificationTests {
    @Test func audioMajorClass() {
        // 0x240404: Wearable headset (Sony WH-1000XM3 reports this family).
        #expect(DeviceKind.from(classOfDevice: 0x240404) == .audio)
        #expect(DeviceKind.from(classOfDevice: 0x240418) == .audio) // headphones
    }

    @Test func peripheralMajorClass() {
        #expect(DeviceKind.from(classOfDevice: 0x002540) == .input) // keyboard
        #expect(DeviceKind.from(classOfDevice: 0x002580) == .input) // mouse
        #expect(DeviceKind.from(classOfDevice: 0x002508) == .input) // gamepad
    }

    @Test func otherMajorClass() {
        #expect(DeviceKind.from(classOfDevice: 0x5A020C) == .other) // phone
        #expect(DeviceKind.from(classOfDevice: 0) == .other)
    }

    @Test func lowEnergyHeuristic() {
        #expect(DeviceKind.isLikelyLowEnergyOnly(classOfDevice: 0))
        #expect(!DeviceKind.isLikelyLowEnergyOnly(classOfDevice: 0x240404))
    }

    @Test func addressNormalization() {
        #expect(normalizeAddress("38:18:4C:E9:EB:2C") == xm3)
        #expect(normalizeAddress(xm3) == xm3)
    }
}

@Suite("Presets and sanitizing")
struct PresetTests {
    @Test func audioPresetIsIdleAndSilentMuteOptIn() {
        let r = DeviceRule.defaultRule(for: .audio)
        #expect(r.triggers == Triggers(macIdle: true, noAudio: true))
        #expect(r.match == .all)
        #expect(r.idleMinutes == 5)
        #expect(r.disconnect)
        #expect(!r.muteOutput)
    }

    @Test func inputPresetNeverUsesIdle() {
        let r = DeviceRule.defaultRule(for: .input)
        #expect(r.triggers == Triggers(lidClosed: true, screenLocked: true))
        #expect(r.match == .any)
        #expect(r.reconnectOnUnlock)
        #expect(!r.muteOutput)
    }

    @Test func sanitizeStripsIdleAndAudioForInput() {
        let raw = DeviceRule(triggers: Triggers(macIdle: true, noAudio: true, lidClosed: true), muteOutput: true)
        let r = raw.sanitized(for: .input)
        #expect(!r.triggers.macIdle)
        #expect(!r.triggers.noAudio)
        #expect(r.triggers.lidClosed)
        #expect(!r.muteOutput)
    }

    @Test func sanitizeStripsAudioOnlyOptionsForOther() {
        let r = DeviceRule(triggers: Triggers(macIdle: true, noAudio: true), muteOutput: true).sanitized(for: .other)
        #expect(r.triggers.macIdle)
        #expect(!r.triggers.noAudio)
        #expect(!r.muteOutput)
    }

    @Test func summaries() {
        #expect(DeviceRule.defaultRule(for: .audio).summary(for: .audio) == "Idle and silent 5 min: disconnect")
        #expect(DeviceRule.defaultRule(for: .input).summary(for: .input) == "Lid closed or locked: disconnect")
        var r = DeviceRule.defaultRule(for: .audio)
        r.muteOutput = true
        r.timeWindow = TimeWindow(startMinute: 22 * 60, endMinute: 7 * 60)
        #expect(r.summary(for: .audio) == "Idle and silent 5 min (22:00 to 07:00): disconnect, mute")
        #expect(DeviceRule(triggers: Triggers()).summary(for: .other) == "No triggers")
    }

    @Test func ignoredAudioAppsRoundTripAndOldRulesLoad() throws {
        var r = DeviceRule.preset(.audio)
        r.ignoredAudioApps = ["com.google.Chrome", "afplay"]
        #expect(try JSONDecoder().decode(DeviceRule.self, from: JSONEncoder().encode(r)) == r)
        let old = #"{"triggers":{"macIdle":true,"noAudio":true,"lidClosed":false,"screenLocked":false}}"#
        #expect(try JSONDecoder().decode(DeviceRule.self, from: Data(old.utf8)).ignoredAudioApps.isEmpty)
    }

    @Test func editorHelpers() {
        // Desktops: the lid trigger is left out of the summary.
        #expect(DeviceRule.preset(.input).summary(for: .input, hasLid: false) == "Locked: disconnect")
        // A rule without actions says so.
        #expect(DeviceRule(triggers: Triggers(macIdle: true), disconnect: false).summary(for: .other) == "Idle 5 min: does nothing")
        #expect(DeviceRule(triggers: Triggers(macIdle: true), disconnect: false).doesNothing)
        // All-day windows are not shown as "10:00 to 10:00".
        var r = DeviceRule(triggers: Triggers(macIdle: true), idleMinutes: 15)
        r.timeWindow = TimeWindow(startMinute: 600, endMinute: 600)
        #expect(r.summary(for: .other) == "Idle 15 min: disconnect")
        // Playback warning.
        #expect(DeviceRule(triggers: Triggers(macIdle: true)).canFireDuringPlayback(for: .audio))
        #expect(DeviceRule(triggers: Triggers(macIdle: true, noAudio: true), match: .any).canFireDuringPlayback(for: .audio))
        #expect(!DeviceRule.preset(.audio).canFireDuringPlayback(for: .audio))
        #expect(!DeviceRule(triggers: Triggers(macIdle: true)).canFireDuringPlayback(for: .other))
    }

    @Test func summaryFollowsTheMatchMode() {
        let both = Triggers(macIdle: true, noAudio: true)
        #expect(DeviceRule(triggers: both, match: .any).summary(for: .audio) == "Idle 5 min or silent 5 min: disconnect")
        #expect(DeviceRule(triggers: Triggers(macIdle: true, noAudio: true, screenLocked: true), match: .any)
            .summary(for: .audio) == "Idle 5 min or silent 5 min or locked: disconnect")
        #expect(DeviceRule(triggers: Triggers(macIdle: true, noAudio: true, screenLocked: true), match: .all)
            .summary(for: .audio) == "Idle and silent 5 min and locked: disconnect")
        #expect(DeviceRule(triggers: Triggers(noAudio: true, screenLocked: true), match: .all)
            .summary(for: .audio) == "Silent 5 min and locked: disconnect")
        #expect(DeviceRule(triggers: Triggers(macIdle: true), idleMinutes: 15).summary(for: .other) == "Idle 15 min: disconnect")
    }

    /// Every summary for "any" must describe a rule that fires on each listed trigger alone.
    @Test func anySummaryNeverClaimsAConjunction() {
        for idle in [false, true] { for silent in [false, true] { for lid in [false, true] { for lock in [false, true] {
            let r = DeviceRule(triggers: Triggers(macIdle: idle, noAudio: silent, lidClosed: lid, screenLocked: lock), match: .any)
            #expect(!r.summary(for: .audio).contains(" and "))
        }}}}
    }

    @Test func displayAsleepTrigger() {
        let r = DeviceRule(triggers: Triggers(noAudio: true, displayAsleep: true), idleMinutes: 5)
        #expect(r.summary(for: .audio) == "Silent 5 min and display asleep: disconnect")
        var s = signals(at: 0)
        s.displayAsleep = true
        #expect(RuleEngine.evaluate(rule: r, kind: .audio, signals: s, silentSeconds: 400).reasons == ["silent 6 min", "display asleep"])
        s.displayAsleep = false
        #expect(!RuleEngine.evaluate(rule: r, kind: .audio, signals: s, silentSeconds: 400).fires)
        // Never for input devices.
        #expect(!DeviceRule(triggers: Triggers(displayAsleep: true)).sanitized(for: .input).triggers.displayAsleep)
        #expect(!Triggers(displayAsleep: true).isEmpty)
    }

    @Test func triggersWithoutDisplayKeyStillLoad() throws {
        let old = #"{"macIdle":true,"noAudio":true,"lidClosed":false,"screenLocked":false}"#
        let t = try JSONDecoder().decode(Triggers.self, from: Data(old.utf8))
        #expect(t == Triggers(macIdle: true, noAudio: true))
    }

    @Test func reconnectNeedsLockOrLidTrigger() {
        let r = DeviceRule(triggers: Triggers(macIdle: true), reconnectOnUnlock: true).sanitized(for: .audio)
        #expect(!r.reconnectOnUnlock)
    }
}

@Suite("Time windows")
struct TimeWindowTests {
    @Test func sameDayWindow() {
        let w = TimeWindow(startMinute: 9 * 60, endMinute: 17 * 60)
        #expect(w.contains(minuteOfDay: 9 * 60))
        #expect(w.contains(minuteOfDay: 12 * 60))
        #expect(!w.contains(minuteOfDay: 17 * 60))
        #expect(!w.contains(minuteOfDay: 8 * 60 + 59))
    }

    @Test func overnightWindow() {
        let w = TimeWindow(startMinute: 22 * 60, endMinute: 7 * 60)
        #expect(w.contains(minuteOfDay: 23 * 60))
        #expect(w.contains(minuteOfDay: 3 * 60))
        #expect(!w.contains(minuteOfDay: 12 * 60))
    }

    @Test func emptyWindowMeansAllDay() {
        #expect(TimeWindow(startMinute: 0, endMinute: 0).contains(minuteOfDay: 700))
    }

    @Test func labels() {
        #expect(TimeWindow.label(0) == "00:00")
        #expect(TimeWindow.label(22 * 60 + 5) == "22:05")
    }
}

@Suite("Rule evaluation (pure)")
struct EvaluationTests {
    let audioRule = DeviceRule.defaultRule(for: .audio)

    @Test func allRequiresEveryTrigger() {
        let idleOnly = RuleEngine.evaluate(rule: audioRule, kind: .audio, signals: signals(at: 0, idle: 600), silentSeconds: 60)
        #expect(!idleOnly.fires)
        let silentOnly = RuleEngine.evaluate(rule: audioRule, kind: .audio, signals: signals(at: 0, idle: 30), silentSeconds: 600)
        #expect(!silentOnly.fires)
        let both = RuleEngine.evaluate(rule: audioRule, kind: .audio, signals: signals(at: 0, idle: 300), silentSeconds: 300)
        #expect(both.fires)
        #expect(both.reasons == ["idle 5 min", "silent 5 min"])
    }

    @Test func audioPlayingBlocksSilentTrigger() {
        let e = RuleEngine.evaluate(rule: audioRule, kind: .audio, signals: signals(at: 0, idle: 900, audio: true), silentSeconds: 900)
        #expect(!e.fires)
    }

    @Test func anyNeedsOneTrigger() {
        let rule = DeviceRule.defaultRule(for: .input)
        #expect(RuleEngine.evaluate(rule: rule, kind: .input, signals: signals(at: 0, lid: true), silentSeconds: 0).fires)
        #expect(RuleEngine.evaluate(rule: rule, kind: .input, signals: signals(at: 0, locked: true), silentSeconds: 0).fires)
        #expect(!RuleEngine.evaluate(rule: rule, kind: .input, signals: signals(at: 0), silentSeconds: 0).fires)
    }

    @Test func inputDeviceIgnoresIdleEvenIfConfigured() {
        let rule = DeviceRule(triggers: Triggers(macIdle: true), match: .any)
        let e = RuleEngine.evaluate(rule: rule, kind: .input, signals: signals(at: 0, idle: 99_999), silentSeconds: 99_999)
        #expect(!e.fires)
    }

    @Test func noTriggersNeverFires() {
        let rule = DeviceRule(triggers: Triggers())
        #expect(!RuleEngine.evaluate(rule: rule, kind: .audio, signals: signals(at: 0, idle: 9999, lid: true, locked: true), silentSeconds: 9999).fires)
    }

    @Test func idleMinutesThreshold() {
        var rule = audioRule
        rule.idleMinutes = 15
        #expect(!RuleEngine.evaluate(rule: rule, kind: .audio, signals: signals(at: 0, idle: 14 * 60), silentSeconds: 20 * 60).fires)
        #expect(RuleEngine.evaluate(rule: rule, kind: .audio, signals: signals(at: 0, idle: 15 * 60), silentSeconds: 15 * 60).fires)
    }

    @Test func timeWindowGatesRule() {
        var rule = audioRule
        rule.timeWindow = TimeWindow(startMinute: 22 * 60, endMinute: 7 * 60)
        #expect(!RuleEngine.evaluate(rule: rule, kind: .audio, signals: signals(at: 0, idle: 900, minute: 12 * 60), silentSeconds: 900).fires)
        #expect(RuleEngine.evaluate(rule: rule, kind: .audio, signals: signals(at: 0, idle: 900, minute: 23 * 60), silentSeconds: 900).fires)
    }
}

@Suite("Rule engine over time")
struct EngineTests {
    @Test func headphoneHeroScenario() {
        // Mac never sleeps; headphones stay connected; user walks away after music stops.
        var engine = RuleEngine()
        let cfg = config(managedHeadphones())
        // Listening while working.
        #expect(engine.tick(signals: signals(at: 0, idle: 0, audio: true), devices: [headphones()], config: cfg).isEmpty)
        // Music stops, user leaves. 4 minutes later: nothing yet.
        #expect(engine.tick(signals: signals(at: 240, idle: 240), devices: [headphones()], config: cfg).isEmpty)
        // 5 minutes after the last audio and 5 minutes idle: disconnect + mute.
        let actions = engine.tick(signals: signals(at: 300, idle: 300), devices: [headphones()], config: cfg)
        #expect(actions == [.disconnect(address: xm3, name: "Wahid WH-1000XM3", muteOutput: false,
                                        reason: "idle 5 min, silent 5 min")])
        // Disconnected now: nothing else happens.
        #expect(engine.tick(signals: signals(at: 330, idle: 330), devices: [headphones(connected: false)], config: cfg).isEmpty)
    }

    @Test func lowEnergyDeviceIsNeverTouched() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones())
        var ble = headphones()
        ble.isLowEnergyOnly = true
        _ = engine.tick(signals: signals(at: 0), devices: [ble], config: cfg)
        #expect(engine.tick(signals: signals(at: 9999, idle: 9999), devices: [ble], config: cfg).isEmpty)
    }

    @Test func usesTheDevicesOwnAudioState() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones())
        // Something keeps the speakers (fallback signal) busy, but the headphones themselves are silent.
        func s(_ t: TimeInterval, own: Bool) -> SystemSignals {
            SystemSignals(now: t0.addingTimeInterval(t), userIdleSeconds: t, audioPlaying: true,
                          deviceAudioRunning: [xm3: own], lidClosed: false, screenLocked: false, minuteOfDay: 600)
        }
        _ = engine.tick(signals: s(0, own: false), devices: [headphones()], config: cfg)
        #expect(engine.tick(signals: s(300, own: false), devices: [headphones()], config: cfg).count == 1)

        // And the reverse: headphones playing keeps them connected even when idle.
        var engine2 = RuleEngine()
        _ = engine2.tick(signals: s(0, own: true), devices: [headphones()], config: cfg)
        #expect(engine2.tick(signals: s(600, own: true), devices: [headphones()], config: cfg).isEmpty)
    }

    @Test func audioMustStaySilentForTheWholeWindow() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones())
        _ = engine.tick(signals: signals(at: 0), devices: [headphones()], config: cfg)
        // A single playing sample in the middle restarts the window.
        _ = engine.tick(signals: signals(at: 150, idle: 150, audio: true), devices: [headphones()], config: cfg)
        #expect(engine.tick(signals: signals(at: 330, idle: 330), devices: [headphones()], config: cfg).isEmpty)
        #expect(engine.tick(signals: signals(at: 450, idle: 450), devices: [headphones()], config: cfg).count == 1)
    }

    @Test func manualReconnectGetsGracePeriod() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones())
        _ = engine.tick(signals: signals(at: 0), devices: [headphones()], config: cfg)
        #expect(engine.tick(signals: signals(at: 300, idle: 300), devices: [headphones()], config: cfg).count == 1)
        _ = engine.tick(signals: signals(at: 330, idle: 330), devices: [headphones(connected: false)], config: cfg)
        // Headphones reconnect (user powered them on, Mac still idle and silent).
        #expect(engine.tick(signals: signals(at: 400, idle: 400), devices: [headphones()], config: cfg).isEmpty)
        #expect(engine.inReconnectGrace(xm3, now: t0.addingTimeInterval(700)))
        #expect(engine.tick(signals: signals(at: 990, idle: 990), devices: [headphones()], config: cfg).isEmpty)
        // Grace over (10 min after reconnect): the rule applies again.
        #expect(engine.tick(signals: signals(at: 1000, idle: 1000), devices: [headphones()], config: cfg).count == 1)
    }

    @Test func muteIsRestoredWhenDeviceReconnects() {
        var engine = RuleEngine()
        var rule = DeviceRule.defaultRule(for: .audio)
        rule.muteOutput = true
        let cfg = config(managedHeadphones(rule))
        _ = engine.tick(signals: signals(at: 0), devices: [headphones()], config: cfg)
        #expect(engine.tick(signals: signals(at: 300, idle: 300), devices: [headphones()], config: cfg)
            == [.disconnect(address: xm3, name: "Wahid WH-1000XM3", muteOutput: true, reason: "idle 5 min, silent 5 min")])
        _ = engine.tick(signals: signals(at: 330, idle: 330), devices: [headphones(connected: false)], config: cfg)
        #expect(engine.tick(signals: signals(at: 900, idle: 0), devices: [headphones()], config: cfg)
            == [.restoreMute(address: xm3, name: "Wahid WH-1000XM3")])
        // Only once.
        #expect(engine.tick(signals: signals(at: 930, idle: 0), devices: [headphones()], config: cfg).isEmpty)
    }

    @Test func unmanagedDeviceIsIgnored() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones(managed: false))
        _ = engine.tick(signals: signals(at: 0), devices: [headphones()], config: cfg)
        #expect(engine.tick(signals: signals(at: 9999, idle: 9999), devices: [headphones()], config: cfg).isEmpty)
    }

    @Test func unknownDeviceIsIgnored() {
        var engine = RuleEngine()
        _ = engine.tick(signals: signals(at: 0), devices: [headphones()], config: AppConfig())
        #expect(engine.tick(signals: signals(at: 9999, idle: 9999), devices: [headphones()], config: AppConfig()).isEmpty)
    }

    @Test func silenceCountsFromConnectionTime() {
        // Headphones turned on while the Mac has been idle for an hour: grace period before disconnecting.
        var engine = RuleEngine()
        let cfg = config(managedHeadphones())
        #expect(engine.tick(signals: signals(at: 0, idle: 3600), devices: [headphones(connected: false)], config: cfg).isEmpty)
        #expect(engine.tick(signals: signals(at: 60, idle: 3660), devices: [headphones()], config: cfg).isEmpty)
        #expect(engine.tick(signals: signals(at: 300, idle: 3900), devices: [headphones()], config: cfg).isEmpty)
        #expect(engine.tick(signals: signals(at: 360, idle: 3960), devices: [headphones()], config: cfg).count == 1)
    }

    @Test func audioResetsSilenceTimer() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones())
        _ = engine.tick(signals: signals(at: 0, idle: 0), devices: [headphones()], config: cfg)
        _ = engine.tick(signals: signals(at: 280, idle: 280, audio: true), devices: [headphones()], config: cfg)
        #expect(engine.silentSeconds(for: xm3, now: t0.addingTimeInterval(400)) == 120)
        #expect(engine.tick(signals: signals(at: 400, idle: 400), devices: [headphones()], config: cfg).isEmpty)
        #expect(engine.tick(signals: signals(at: 580, idle: 580), devices: [headphones()], config: cfg).count == 1)
    }

    @Test func wakeRestartsSilenceWindows() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones())
        _ = engine.tick(signals: signals(at: 0), devices: [headphones()], config: cfg)
        // Mac sleeps for 8 hours with the headphones connected (e.g. lid closed on a dock),
        // then wakes: without the reset this looks like 8 h of silence plus 8 h idle.
        engine.resumeAfterGap(at: t0.addingTimeInterval(8 * 3600))
        #expect(engine.silentSeconds(for: xm3, now: t0.addingTimeInterval(8 * 3600 + 30)) == 30)
        #expect(engine.tick(signals: signals(at: 8 * 3600 + 30, idle: 30_000), devices: [headphones()], config: cfg).isEmpty)
        // A full silent window after wake still fires.
        #expect(engine.tick(signals: signals(at: 8 * 3600 + 330, idle: 30_300), devices: [headphones()], config: cfg).count == 1)
    }

    @Test func pauseSuppressesActions() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones(), pausedUntil: t0.addingTimeInterval(3600))
        _ = engine.tick(signals: signals(at: 0), devices: [headphones()], config: cfg)
        #expect(engine.tick(signals: signals(at: 600, idle: 600), devices: [headphones()], config: cfg).isEmpty)
        // Pause expired.
        #expect(engine.tick(signals: signals(at: 3700, idle: 3700), devices: [headphones()], config: cfg).count == 1)
    }

    @Test func devicePauseOnlyAffectsThatDevice() {
        var engine = RuleEngine()
        var hp = managedHeadphones()
        hp.pausedUntil = t0.addingTimeInterval(3600)
        let other = ManagedDevice(address: keyboard, name: "Speaker", kind: .other, managed: true,
                                  rule: DeviceRule(triggers: Triggers(macIdle: true), idleMinutes: 5))
        let cfg = config(hp, other)
        let speaker = DeviceSnapshot(address: keyboard, name: "Speaker", kind: .other, isConnected: true)
        _ = engine.tick(signals: signals(at: 0), devices: [headphones(), speaker], config: cfg)
        let a = engine.tick(signals: signals(at: 600, idle: 600), devices: [headphones(), speaker], config: cfg)
        #expect(a.count == 1)
        if case let .disconnect(address, _, _, _) = a.first { #expect(address == keyboard) }
        #expect(cfg.isPaused(xm3, at: t0.addingTimeInterval(600)))
        // Device pause over.
        #expect(engine.tick(signals: signals(at: 3700, idle: 3700), devices: [headphones()], config: cfg).count == 1)
    }

    @Test func pauseHelpers() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let evening = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 08:00 UTC
        let morning = AppConfig.next(hour: 8, after: evening.addingTimeInterval(1), calendar: cal)
        #expect(morning == evening.addingTimeInterval(86_400))
        #expect(AppConfig.next(hour: 9, after: evening, calendar: cal) == evening.addingTimeInterval(3600))
        #expect(!AppConfig(pausedUntil: AppConfig.indefinitely).isPaused(at: AppConfig.indefinitely))
        #expect(AppConfig(pausedUntil: AppConfig.indefinitely).isPaused(at: Date()))
    }

    @Test func devicePauseSurvivesSaveAndOldFilesLoad() throws {
        var hp = managedHeadphones()
        hp.pausedUntil = Date(timeIntervalSince1970: 1_900_000_000)
        let data = try JSONEncoder().encode(hp)
        #expect(try JSONDecoder().decode(ManagedDevice.self, from: data) == hp)
        // A v0.1 entry without the field still loads.
        let old = #"{"address":"38-18-4c-e9-eb-2c","name":"XM3","kind":"audio","managed":true,"rule":{"triggers":{"macIdle":true,"noAudio":true,"lidClosed":false,"screenLocked":false}}}"#
        #expect(try JSONDecoder().decode(ManagedDevice.self, from: Data(old.utf8)).pausedUntil == nil)
    }

    @Test func cooldownPreventsRepeatedDisconnects() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones())
        _ = engine.tick(signals: signals(at: 0), devices: [headphones()], config: cfg)
        #expect(engine.tick(signals: signals(at: 300, idle: 300), devices: [headphones()], config: cfg).count == 1)
        // Disconnect failed and the device is still connected: wait for the cooldown before retrying.
        #expect(engine.tick(signals: signals(at: 330, idle: 330), devices: [headphones()], config: cfg).isEmpty)
        #expect(engine.tick(signals: signals(at: 430, idle: 430), devices: [headphones()], config: cfg).count == 1)
    }

    @Test func failedDisconnectsBackOff() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones())
        var attempts: [TimeInterval] = []
        var t: TimeInterval = 0
        while t <= 3600 {
            // The device never leaves: every disconnect fails.
            let a = engine.tick(signals: signals(at: t, idle: 100_000), devices: [headphones()], config: cfg)
            if a.contains(where: { if case .disconnect = $0 { return true }; return false }) { attempts.append(t) }
            t += 30
        }
        // 2, 4, 8, 16 then 30 min apart: a handful per hour instead of one every two minutes.
        #expect(attempts.count <= 6)
        #expect(attempts.count >= 4)
        #expect(!engine.gaveUpOn.contains(xm3)) // retries are not "drops"
    }

    @Test func userActivityResetsBackOff() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones(DeviceRule(triggers: Triggers(noAudio: true))))
        _ = engine.tick(signals: signals(at: 0, idle: 100_000), devices: [headphones()], config: cfg)
        #expect(engine.tick(signals: signals(at: 300, idle: 100_000), devices: [headphones()], config: cfg).count == 1)
        #expect(engine.tick(signals: signals(at: 420, idle: 100_000), devices: [headphones()], config: cfg).count == 1)
        #expect(engine.retryDelay(xm3) == 240)
        _ = engine.tick(signals: signals(at: 450, idle: 5), devices: [headphones()], config: cfg)
        #expect(engine.retryDelay(xm3) == 120)
    }

    @Test func deviceThatKeepsReconnectingIsLeftAloneUntilUserIsBack() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones())
        var connected = true
        var drops = 0
        var gaveUp = 0
        var t: TimeInterval = 0
        while t < 4 * 3600 {
            let a = engine.tick(signals: signals(at: t, idle: 100_000), devices: [headphones(connected: connected)], config: cfg)
            for action in a {
                if case .disconnect = action { drops += 1; connected = false }
                if case .gaveUp(_, _, 3) = action { gaveUp += 1 }
            }
            if !a.contains(where: { if case .disconnect = $0 { return true }; return false }) && !connected { connected = true }
            t += 30
        }
        #expect(drops == 3)
        #expect(gaveUp == 1)
        // The user is back: counters reset, and the rule applies again on the next away period.
        _ = engine.tick(signals: signals(at: t, idle: 0), devices: [headphones()], config: cfg)
        #expect(engine.gaveUpOn.isEmpty)
        #expect(engine.dropsWhileAway.isEmpty)
    }

    @Test func muteOnlyRuleFiresOncePerEpisode() {
        var engine = RuleEngine()
        let rule = DeviceRule(triggers: Triggers(macIdle: true), idleMinutes: 5, disconnect: false, muteOutput: true)
        let cfg = config(managedHeadphones(rule))
        _ = engine.tick(signals: signals(at: 0), devices: [headphones()], config: cfg)
        #expect(engine.tick(signals: signals(at: 300, idle: 300), devices: [headphones()], config: cfg)
            == [.mute(address: xm3, name: "Wahid WH-1000XM3", reason: "idle 5 min")])
        #expect(engine.tick(signals: signals(at: 900, idle: 900), devices: [headphones()], config: cfg).isEmpty)
        // User comes back: the mute is undone. Then leaves again: new episode.
        #expect(engine.tick(signals: signals(at: 960, idle: 0), devices: [headphones()], config: cfg)
            == [.restoreMute(address: xm3, name: "Wahid WH-1000XM3")])
        #expect(engine.tick(signals: signals(at: 1260, idle: 300), devices: [headphones()], config: cfg).count == 1)
    }

    @Test func muteIsRestoredWhenUserIsBackEvenIfDeviceIsNot() {
        var engine = RuleEngine()
        var rule = DeviceRule.defaultRule(for: .audio)
        rule.muteOutput = true
        let cfg = config(managedHeadphones(rule))
        _ = engine.tick(signals: signals(at: 0), devices: [headphones()], config: cfg)
        #expect(engine.tick(signals: signals(at: 300, idle: 300), devices: [headphones()], config: cfg).count == 1)
        // Still away: stays muted.
        #expect(engine.tick(signals: signals(at: 600, idle: 600), devices: [headphones(connected: false)], config: cfg).isEmpty)
        // Back at the Mac but the screen is still locked: not yet.
        #expect(engine.tick(signals: signals(at: 630, idle: 5, locked: true), devices: [headphones(connected: false)], config: cfg).isEmpty)
        // Unlocked and active, headphones still off: restored, once.
        #expect(engine.tick(signals: signals(at: 660, idle: 5), devices: [headphones(connected: false)], config: cfg)
            == [.restoreMute(address: xm3, name: "Wahid WH-1000XM3")])
        #expect(engine.tick(signals: signals(at: 690, idle: 5), devices: [headphones()], config: cfg).isEmpty)
    }

    @Test func muteMadeWhileUserIsActiveWaitsForNewInput() {
        // Silent-only rule: fires while the user is working (idle 10 s).
        var engine = RuleEngine()
        let rule = DeviceRule(triggers: Triggers(noAudio: true), muteOutput: true)
        let cfg = config(managedHeadphones(rule))
        _ = engine.tick(signals: signals(at: 0, idle: 0), devices: [headphones()], config: cfg)
        #expect(engine.tick(signals: signals(at: 300, idle: 10), devices: [headphones()], config: cfg).count == 1)
        // No input since the mute: stays muted.
        #expect(engine.tick(signals: signals(at: 330, idle: 40), devices: [headphones(connected: false)], config: cfg).isEmpty)
        // New input after the mute: restored.
        #expect(engine.tick(signals: signals(at: 360, idle: 5), devices: [headphones(connected: false)], config: cfg)
            == [.restoreMute(address: xm3, name: "Wahid WH-1000XM3")])
    }

    @Test func muteOnLidCloseWaitsForInputAfterIt() {
        var engine = RuleEngine()
        let rule = DeviceRule(triggers: Triggers(lidClosed: true), muteOutput: true)
        let cfg = config(managedHeadphones(rule))
        _ = engine.tick(signals: signals(at: 0, idle: 2), devices: [headphones()], config: cfg)
        #expect(engine.tick(signals: signals(at: 30, idle: 3, lid: true), devices: [headphones()], config: cfg).count == 1)
        #expect(engine.tick(signals: signals(at: 60, idle: 33, lid: true), devices: [headphones(connected: false)], config: cfg).isEmpty)
    }

    @Test func adoptedMuteFromAnEarlierRunIsRestored() {
        var engine = RuleEngine()
        engine.adoptMuted([xm3.uppercased()], at: t0)
        // Unknown device name falls back to the address.
        #expect(engine.tick(signals: signals(at: 0, idle: 3600), devices: [], config: AppConfig()).isEmpty)
        #expect(engine.tick(signals: signals(at: 30, idle: 0), devices: [], config: AppConfig())
            == [.restoreMute(address: xm3, name: xm3)])
    }

    @Test func forgetMutedDropsPendingRestores() {
        var engine = RuleEngine()
        engine.adoptMuted([xm3], at: t0)
        engine.forgetMuted()
        #expect(engine.tick(signals: signals(at: 0), devices: [headphones()], config: AppConfig()).isEmpty)
    }

    @Test func keyboardDisconnectsOnLockAndReconnectsOnUnlock() {
        var engine = RuleEngine()
        let kb = ManagedDevice(address: keyboard, name: "Keyboard", kind: .input, managed: true)
        let cfg = config(kb)
        #expect(engine.tick(signals: signals(at: 0), devices: [keyboardDevice()], config: cfg).isEmpty)
        let locked = engine.tick(signals: signals(at: 30, idle: 30, locked: true), devices: [keyboardDevice()], config: cfg)
        #expect(locked == [.disconnect(address: keyboard, name: "Keyboard", muteOutput: false, reason: "screen locked")])
        #expect(engine.awaitingReconnect.contains(keyboard))
        #expect(engine.tick(signals: signals(at: 60, locked: true), devices: [keyboardDevice(connected: false)], config: cfg).isEmpty)
        let unlocked = engine.tick(signals: signals(at: 90), devices: [keyboardDevice(connected: false)], config: cfg)
        #expect(unlocked == [.reconnect(address: keyboard, name: "Keyboard", reason: "unlocked")])
        #expect(engine.awaitingReconnect.isEmpty)
    }

    @Test func noReconnectWhenOptionOff() {
        var engine = RuleEngine()
        var rule = DeviceRule.defaultRule(for: .input)
        rule.reconnectOnUnlock = false
        let cfg = config(ManagedDevice(address: keyboard, name: "Keyboard", kind: .input, managed: true, rule: rule))
        _ = engine.tick(signals: signals(at: 0), devices: [keyboardDevice()], config: cfg)
        #expect(engine.tick(signals: signals(at: 30, lid: true), devices: [keyboardDevice()], config: cfg).count == 1)
        #expect(engine.tick(signals: signals(at: 60), devices: [keyboardDevice(connected: false)], config: cfg).isEmpty)
    }

    @Test func noReconnectIfUserReconnectedManually() {
        var engine = RuleEngine()
        let cfg = config(ManagedDevice(address: keyboard, name: "Keyboard", kind: .input, managed: true))
        _ = engine.tick(signals: signals(at: 0), devices: [keyboardDevice()], config: cfg)
        _ = engine.tick(signals: signals(at: 30, locked: true), devices: [keyboardDevice()], config: cfg)
        // Device came back by itself while still locked.
        _ = engine.tick(signals: signals(at: 200, locked: true), devices: [keyboardDevice(connected: true)], config: cfg)
        let actions = engine.tick(signals: signals(at: 260), devices: [keyboardDevice(connected: true)], config: cfg)
        #expect(!actions.contains { if case .reconnect = $0 { return true } else { return false } })
    }

    @Test func multipleDevicesIndependent() {
        var engine = RuleEngine()
        let cfg = config(managedHeadphones(), ManagedDevice(address: keyboard, name: "Keyboard", kind: .input, managed: true))
        _ = engine.tick(signals: signals(at: 0), devices: [headphones(), keyboardDevice()], config: cfg)
        // Idle and silent, lid open, unlocked: only the headphones go.
        let a = engine.tick(signals: signals(at: 300, idle: 300), devices: [headphones(), keyboardDevice()], config: cfg)
        #expect(a.count == 1)
        if case let .disconnect(address, _, _, _) = a.first { #expect(address == xm3) } else { Issue.record("expected disconnect") }
    }
}

@Suite("Input device safety")
struct InputSafetyTests {
    let mouse = "11-22-33-44-55-66"

    func kb(_ connected: Bool = true) -> DeviceSnapshot {
        DeviceSnapshot(address: keyboard, name: "Keyboard", kind: .input, isConnected: connected, inputRole: .keyboard)
    }

    func mouseDevice(_ connected: Bool = true) -> DeviceSnapshot {
        DeviceSnapshot(address: mouse, name: "Mouse", kind: .input, isConnected: connected, inputRole: .pointer)
    }

    func desktop(at t: TimeInterval, locked: Bool = true, keyboard: Bool = false, pointer: Bool = false) -> SystemSignals {
        SystemSignals(now: t0.addingTimeInterval(t), userIdleSeconds: 0, audioPlaying: false, lidClosed: false,
                      screenLocked: locked, minuteOfDay: 720, otherKeyboardAvailable: keyboard, otherPointerAvailable: pointer)
    }

    var cfg: AppConfig {
        config(ManagedDevice(address: keyboard, name: "Keyboard", kind: .input, managed: true),
               ManagedDevice(address: mouse, name: "Mouse", kind: .input, managed: true))
    }

    @Test func rolesFromClassOfDevice() {
        #expect(InputRole.from(classOfDevice: 0x002540) == .keyboard)
        #expect(InputRole.from(classOfDevice: 0x000540) == .keyboard) // Magic Keyboard with Numeric Keypad
        #expect(InputRole.from(classOfDevice: 0x002580) == .pointer)
        #expect(InputRole.from(classOfDevice: 0x0025C0) == .both)
        #expect(InputRole.from(classOfDevice: 0x002508) == nil) // gamepad
        #expect(InputRole.from(classOfDevice: 0x240404) == nil) // headset
    }

    @Test func desktopKeepsTheOnlyKeyboardAndMouseOnLock() {
        var engine = RuleEngine()
        _ = engine.tick(signals: desktop(at: 0, locked: false), devices: [kb(), mouseDevice()], config: cfg)
        let a = engine.tick(signals: desktop(at: 30), devices: [kb(), mouseDevice()], config: cfg)
        #expect(a == [.keptForSafety(address: keyboard, name: "Keyboard", reason: "no other keyboard to unlock the Mac with"),
                      .keptForSafety(address: mouse, name: "Mouse", reason: "no other pointing device to unlock the Mac with")])
        // Reported once per episode, never disconnected.
        #expect(engine.tick(signals: desktop(at: 60), devices: [kb(), mouseDevice()], config: cfg).isEmpty)
        #expect(engine.tick(signals: desktop(at: 600), devices: [kb(), mouseDevice()], config: cfg).isEmpty)
    }

    @Test func laptopWithLidOpenDisconnectsAsBefore() {
        var engine = RuleEngine()
        _ = engine.tick(signals: desktop(at: 0, locked: false, keyboard: true, pointer: true), devices: [kb(), mouseDevice()], config: cfg)
        let a = engine.tick(signals: desktop(at: 30, keyboard: true, pointer: true), devices: [kb(), mouseDevice()], config: cfg)
        #expect(a.count == 2)
        #expect(a.allSatisfy { if case .disconnect = $0 { return true }; return false })
    }

    @Test func laptopLidClosedToSleepDisconnects() {
        // Lid shut and the Mac going to sleep: the built-in keyboard is back once the lid opens.
        var engine = RuleEngine()
        let lid = { (t: TimeInterval, closed: Bool) in
            SystemSignals(now: t0.addingTimeInterval(t), userIdleSeconds: 0, audioPlaying: false, lidClosed: closed,
                          screenLocked: false, minuteOfDay: 720, otherKeyboardAvailable: true, otherPointerAvailable: true)
        }
        _ = engine.tick(signals: lid(0, false), devices: [kb(), mouseDevice()], config: cfg)
        let a = engine.tick(signals: lid(30, true), devices: [kb(), mouseDevice()], config: cfg)
        #expect(a.count == 2)
        #expect(a.allSatisfy { if case .disconnect = $0 { return true }; return false })
    }

    @Test func secondKeyboardMayGoWhenOneStays() {
        var engine = RuleEngine()
        let other = "77-88-99-aa-bb-cc"
        let kb2 = DeviceSnapshot(address: other, name: "Keyboard 2", kind: .input, isConnected: true, inputRole: .keyboard)
        let cfg2 = config(ManagedDevice(address: keyboard, name: "Keyboard", kind: .input, managed: true),
                          ManagedDevice(address: other, name: "Keyboard 2", kind: .input, managed: true))
        _ = engine.tick(signals: desktop(at: 0, locked: false, pointer: true), devices: [kb(), kb2], config: cfg2)
        let a = engine.tick(signals: desktop(at: 30, pointer: true), devices: [kb(), kb2], config: cfg2)
        // Exactly one goes, one stays.
        #expect(a.filter { if case .disconnect = $0 { return true }; return false }.count == 1)
        #expect(a.filter { if case .keptForSafety = $0 { return true }; return false }.count == 1)
    }

    @Test func unmanagedOtherKeyboardStillCountsAsAWayIn() {
        var engine = RuleEngine()
        let other = "77-88-99-aa-bb-cc"
        let spare = DeviceSnapshot(address: other, name: "Spare", kind: .input, isConnected: true, inputRole: .both)
        _ = engine.tick(signals: desktop(at: 0, locked: false), devices: [kb(), mouseDevice(), spare], config: cfg)
        let a = engine.tick(signals: desktop(at: 30), devices: [kb(), mouseDevice(), spare], config: cfg)
        #expect(a.count == 2)
        #expect(a.allSatisfy { if case .disconnect = $0 { return true }; return false })
    }

    @Test func gamepadHasNoRoleAndIsNotGuarded() {
        var engine = RuleEngine()
        let pad = DeviceSnapshot(address: keyboard, name: "Pad", kind: .input, isConnected: true)
        let c = config(ManagedDevice(address: keyboard, name: "Pad", kind: .input, managed: true))
        _ = engine.tick(signals: desktop(at: 0, locked: false), devices: [pad], config: c)
        #expect(engine.tick(signals: desktop(at: 30), devices: [pad], config: c).count == 1)
    }

    @Test func keptStateResetsWhenRuleStopsHolding() {
        var engine = RuleEngine()
        _ = engine.tick(signals: desktop(at: 0, locked: false), devices: [kb()], config: cfg)
        #expect(engine.tick(signals: desktop(at: 30), devices: [kb()], config: cfg).count == 1)
        _ = engine.tick(signals: desktop(at: 60, locked: false), devices: [kb()], config: cfg)
        // Next lock: reported again.
        #expect(engine.tick(signals: desktop(at: 90), devices: [kb()], config: cfg).count == 1)
    }
}

@Suite("Persistence")
struct PersistenceTests {
    func tempStore() -> ConfigStore {
        ConfigStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("unpair-tests-\(UUID().uuidString)", isDirectory: true))
    }

    @Test func configRoundTrip() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        var rule = DeviceRule.defaultRule(for: .audio)
        rule.timeWindow = TimeWindow(startMinute: 60, endMinute: 120)
        let cfg = config(managedHeadphones(rule), pausedUntil: Date(timeIntervalSince1970: 1_900_000_000))
        try store.save(cfg)
        #expect(store.loadConfig() == cfg)
    }

    @Test func missingFileGivesDefaults() {
        let store = tempStore()
        #expect(store.loadConfig() == AppConfig())
        #expect(store.loadActivity().events.isEmpty)
    }

    @Test func tolerantDecodingOfPartialConfig() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let json = """
        {"devices":{"38-18-4c-e9-eb-2c":{"address":"38-18-4c-e9-eb-2c","name":"XM3","kind":"audio","managed":true,
         "rule":{"triggers":{"macIdle":true,"noAudio":true,"lidClosed":false,"screenLocked":false}}}}}
        """
        try json.data(using: .utf8)!.write(to: store.configURL)
        let cfg = store.loadConfig()
        #expect(cfg.checkIntervalSeconds == 30)
        #expect(cfg.device(xm3)?.rule.idleMinutes == 5)
        #expect(cfg.device(xm3)?.rule.disconnect == true)
    }

    @Test func activityEventsKeepDeviceAndDetailsAndOldLogsLoad() throws {
        let e = ActivityEvent(date: t0, kind: .disconnect, message: "Disconnected XM3", address: "38:18:4C:E9:EB:2C",
                              details: "idle 6 min · audio silent · lid open · unlocked")
        #expect(e.address == xm3)
        let data = try JSONEncoder().encode(ActivityLog(events: [e]))
        #expect(try JSONDecoder().decode(ActivityLog.self, from: data).events == [e])
        let old = #"{"limit":50,"events":[{"id":"728DFE5A-3B0D-46D1-A1C9-EC5F637DCEB8","date":0,"kind":"info","message":"Unpair started"}]}"#
        let loaded = try JSONDecoder().decode(ActivityLog.self, from: Data(old.utf8))
        #expect(loaded.events.first?.address == nil)
    }

    @Test func signalsSummaryForTheLog() {
        var s = signals(at: 0, idle: 400, locked: true)
        s.deviceAudioRunning = [xm3: false]
        #expect(s.summary(for: xm3) == "idle 6 min · audio silent · lid open · locked")
        #expect(s.summary(for: keyboard) == "idle 6 min · default output silent · lid open · locked")
    }

    @Test func notifySettingDefaultsOffAndRoundTrips() throws {
        #expect(!AppConfig().notifyOnDisconnect)
        let cfg = AppConfig(notifyOnDisconnect: true)
        #expect(try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(cfg)).notifyOnDisconnect)
    }

    func writeConfig(_ json: String, to store: ConfigStore) throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try json.data(using: .utf8)!.write(to: store.configURL)
    }

    func backups(in store: ConfigStore) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? [])
            .filter { $0.hasPrefix("config.backup-") }
    }

    @Test func missingTriggerKeysDefaultToOff() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try writeConfig("""
        {"devices":{"38-18-4c-e9-eb-2c":{"address":"38-18-4c-e9-eb-2c","name":"XM3","kind":"audio","managed":true,
         "rule":{"triggers":{"macIdle":true}}}}}
        """, to: store)
        let loaded = store.loadConfigReportingProblems()
        #expect(loaded.config.device(xm3)?.rule.triggers == Triggers(macIdle: true))
        // Defaults were filled in: reported as a non-lossy format update, original kept.
        guard case let .adjusted(backup?)? = loaded.problem else { Issue.record("expected adjusted"); return }
        #expect(loaded.problem?.isLossy == false)
        #expect(FileManager.default.fileExists(atPath: backup.path))
    }

    @Test func unknownValuesFallBackPerField() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try writeConfig("""
        {"devices":{"38-18-4c-e9-eb-2c":{"address":"38-18-4c-e9-eb-2c","name":"XM3","kind":"wearable","managed":true,
         "rule":{"match":"sequence","triggers":{"macIdle":true}}}}}
        """, to: store)
        let loaded = store.loadConfigReportingProblems()
        let device = loaded.config.device(xm3)
        guard case .adjusted(_?)? = loaded.problem else { Issue.record("per-field fallback must be reported"); return }
        #expect(device?.kind == .other)
        #expect(device?.rule.match == .all)
        #expect(device?.managed == true)
    }

    @Test func oneBadDeviceDoesNotDropTheOthers() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try writeConfig("""
        {"devices":{
          "38-18-4c-e9-eb-2c":{"address":"38-18-4c-e9-eb-2c","name":"XM3","kind":"audio","managed":true,"rule":{}},
          "broken":{"name":"no address"}}}
        """, to: store)
        let loaded = store.loadConfigReportingProblems()
        #expect(loaded.config.devices.count == 1)
        #expect(loaded.config.device(xm3)?.managed == true)
        guard case let .skippedDevices(count, backup?)? = loaded.problem else { Issue.record("expected skippedDevices"); return }
        #expect(count == 1)
        #expect(FileManager.default.fileExists(atPath: backup.path))
    }

    @Test func unreadableFileIsBackedUpBeforeDefaults() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try writeConfig("{ not json", to: store)
        let loaded = store.loadConfigReportingProblems()
        #expect(loaded.config == AppConfig())
        guard case let .unreadable(backup?)? = loaded.problem else { Issue.record("expected unreadable"); return }
        #expect(try String(contentsOf: backup, encoding: .utf8) == "{ not json")
        #expect(backups(in: store).count == 1)
    }

    @Test func newerVersionIsReportedAndBackedUp() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try writeConfig("""
        {"version":99,"devices":{"38-18-4c-e9-eb-2c":{"address":"38-18-4c-e9-eb-2c","name":"XM3","kind":"audio","managed":true}}}
        """, to: store)
        let loaded = store.loadConfigReportingProblems()
        #expect(loaded.config.device(xm3)?.managed == true)
        guard case .newerVersion(99, _)? = loaded.problem else { Issue.record("expected newerVersion"); return }
    }

    @Test func failedBackupIsStillReported() throws {
        let store = tempStore()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
            try? FileManager.default.removeItem(at: store.directory)
        }
        try writeConfig("{ not json", to: store)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: store.directory.path)
        let loaded = store.loadConfigReportingProblems()
        #expect(loaded.problem == .unreadable(backup: nil))
        #expect(loaded.problem?.message.contains("will not be overwritten") == true)
    }

    @Test func healthyFileMakesNoBackup() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(config(managedHeadphones()))
        #expect(store.loadConfigReportingProblems().problem == nil)
        #expect(backups(in: store).isEmpty)
    }

    @Test func activityLogIsBounded() throws {
        var log = ActivityLog()
        for i in 0..<60 { log.append(ActivityEvent(date: t0.addingTimeInterval(Double(i)), kind: .info, message: "e\(i)")) }
        #expect(log.events.count == 50)
        #expect(log.events.first?.message == "e59")
        #expect(log.events.last?.message == "e10")
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(log)
        #expect(store.loadActivity().events.count == 50)
    }
}
