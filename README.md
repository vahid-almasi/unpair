# Unpair

Unpair is a small macOS menu bar app that disconnects chosen Bluetooth devices from a Mac that never sleeps, so the devices can power themselves off and keep their battery.

It never turns Bluetooth off. It only drops the links you pick, so Find My, Apple Watch unlock and your other devices keep working.

```sh
brew install vahid-almasi/tap/unpair && unpair-install
```

<p align="center">
  <img src="docs/menubar-popover.png" width="360" alt="Unpair menu bar popover listing paired Bluetooth devices">
  <img src="docs/settings-device.png" width="480" alt="Per-device rule editor">
</p>

## Why this exists

My Sony WH-1000XM3 headphones kept dying overnight. The cause was not the headphones, it was the Mac: it never sleeps (AI agents and long running jobs keep it awake), so the headphones stay connected forever. The XM3 has no wear sensor, and it only turns itself off after a while *without a connection*. As long as the Mac holds on to them, they sit there connected and silent until the battery is empty.

Existing tools act when the Mac **sleeps** or the lid closes. On a desk Mac, a docked laptop, a Mac mini or Studio that stays awake, those triggers never fire. Unpair's rules are about what you are doing instead: when the Mac has been idle and the headphones themselves have played nothing for five minutes, drop the connection. The headphones notice they are alone and switch off on their own.

## Works for any Bluetooth device

Headphones are the hero case, but every paired Classic Bluetooth device gets its own rule:

| Device | Default rule |
| --- | --- |
| Headphones, speakers, other audio | Mac idle **and** no audio on that device for 5 minutes: disconnect |
| Keyboard, mouse, trackpad, game controller | Lid closed **or** screen locked: disconnect, reconnect on unlock |
| Anything else | Mac idle for 15 minutes: disconnect |

Triggers can be combined freely (all of them or any of them):

- Mac idle for 5, 10, 15 or 30 minutes
- No audio on the device's own output for that long (audio devices only)
- Lid closed (hidden on Macs without a lid)
- Screen locked
- Display asleep (the screens turned off after the delay in System Settings): the most reliable "nobody is here" signal on a Mac that never sleeps, since background jobs do not reset it
- Only within a time window, for example 22:00 to 07:00

Input devices never get the idle or display-asleep trigger, because you would have no way to wake the Mac once your keyboard and mouse are gone. For the same reason Unpair never disconnects the last keyboard or pointing device you could unlock the Mac with: when no built-in (not shut away in clamshell mode) or USB keyboard or pointer is available and no other Bluetooth one stays connected, the rule waits and the Activity log says so.

The lid trigger counts only when closing the lid sends the Mac to sleep. In clamshell mode (lid shut, external display, Bluetooth keyboard and mouse) the lid is ignored, otherwise it would drop the very devices you are using.

Actions: disconnect, optionally mute the Mac output (off by default; the previous mute state comes back as soon as you are back at the Mac or the device reconnects, also after a restart of Unpair, and the menu offers an Unmute button meanwhile), reconnect on unlock (lid and lock rules).

If a device you turned on yourself reconnects, Unpair leaves it alone for 10 minutes before its rule can apply again, so a manual power-on always wins.

Bluetooth Low Energy only devices are listed but greyed out: disconnecting them through IOBluetooth is unreliable, so Unpair does not try.

### Compared with

| | Trigger | Per device | Awake Mac |
| --- | --- | --- | --- |
| [Bluesnooze](https://github.com/odlp/bluesnooze) | Sleep | No, turns the whole radio off | No |
| [Unhitch](https://github.com/toivokallio/unhitch) | Lid close, sleep | Yes | No (lid or sleep only) |
| [ToothFairy](https://c-command.com/toothfairy) | Manual | Yes | Manual only |
| **Unpair** | Idle, no audio, lock, lid, time window | Yes | Yes |

## Install

Requires macOS 13 or newer, Apple silicon or Intel (the release zip is a universal app).

### Homebrew (recommended)

```sh
brew install vahid-almasi/tap/unpair
unpair-install          # copies Unpair.app to ~/Applications and opens it
```

The formula builds Unpair from source on your Mac with the Command Line Tools. A locally built app carries no quarantine flag, so it opens without Gatekeeper prompts even though it is not notarized. Homebrew cannot write to `/Applications`, which is why `unpair-install` copies the app to `~/Applications`. Run it again after `brew upgrade unpair`.

### From source

Only the Xcode Command Line Tools are needed (Swift 6), no Xcode:

```sh
git clone https://github.com/vahid-almasi/unpair.git
cd unpair
make test       # rule engine tests
make install    # builds build/Unpair.app, copies it to ~/Applications, opens it
```

`make app` only builds `build/Unpair.app` (universal; `ARCHS= make app` builds for this Mac only), `make zip` also makes a release zip, `make uninstall` removes the app.

### Download

1. Download `Unpair-x.y.z.zip` from [Releases](https://github.com/vahid-almasi/unpair/releases), unzip it and move `Unpair.app` to Applications.
2. Open it once. macOS blocks it because it is ad-hoc signed, not notarized (there is no paid Apple developer account behind this project).
3. Open **System Settings > Privacy & Security**, scroll down, click **Open Anyway** next to the Unpair message, and confirm. This is needed once per download.

## First run

1. Click the headphones icon in the menu bar, then **Grant Bluetooth Access** and allow it. Unpair needs it to list and disconnect devices.
2. Switch on the devices you want Unpair to manage. Click a device to edit its rule.
3. Optional: turn on **Launch at login** in Settings (offered when Unpair runs from an Applications folder).

Because builds are ad-hoc signed, macOS may not recognise an updated build as the same app. After an update it can ask for Bluetooth access again and you may have to switch launch at login off and on.

`unpair --version` prints the version. `unpair --status` (Homebrew) or `Unpair.app/Contents/MacOS/Unpair --status` prints what Unpair sees: idle time, audio, lid, lock and every paired device. Decisions are logged to the unified log:

```sh
log show --last 1h --predicate 'subsystem == "io.github.vahid-almasi.unpair"'
```

## How it works

Every 30 seconds, and right away when the screen locks or unlocks, the display sleeps or wakes, the Mac is about to sleep or wakes, or a device connects or disconnects, Unpair reads a few cheap system values:

- **Idle time**: `CGEventSource.secondsSinceLastEventType` for any input in the login session (no Input Monitoring permission), with `HIDIdleTime` from `IOHIDSystem` as a fallback.
- **Audio on the device**: `kAudioDevicePropertyDeviceIsRunningSomewhere` on the headphones' own CoreAudio device, matched by the Bluetooth address in its UID. "No audio" only counts once the device has been silent for the whole window. On macOS 14.2 and newer Unpair asks CoreAudio which apps have output running on the device (`kAudioHardwarePropertyProcessObjectList`) and shows them in Settings and `unpair --status`. Browsers, call apps and audio utilities often keep a silent stream open; click **Ignore** next to such an app and it no longer counts as playing for that device. Silence is counted from the later of the last audio and the moment the device connected, so a device you just turned on gets a fresh window.
- **Display**: `NSWorkspace.screensDidSleepNotification` and `screensDidWakeNotification`, with `CGDisplayIsAsleep` at launch.
- **Lid**: `AppleClamshellState` on `IOPMrootDomain`. Macs without that property have no lid, and the lid trigger is hidden.
- **Screen lock**: the `com.apple.screenIsLocked` and `com.apple.screenIsUnlocked` notifications, plus the login session state read at launch.
- **Sleep and user switching**: after wake every silence window starts again, and while another user has the screen (fast user switching) Unpair does nothing, so it never drops headphones someone else is wearing.
- **Devices**: `IOBluetoothDevice.pairedDevices()`, classified by their Bluetooth Class of Device, and `IOBluetoothDevice.register(forConnectNotifications:)` for reconnects.

The rule engine (`Sources/UnpairCore`) is plain Swift with no system calls and is fully unit tested; the app injects these values and carries out the actions it returns. Disconnecting calls `IOBluetoothDevice.closeConnection()`, then polls `isConnected()` for about five seconds and retries once, because the call returns before the link is really gone.

## Privacy and permissions

- **No network access.** No analytics, no update checks, no connections of any kind.
- **Bluetooth** is the only permission. It is requested from the Grant button, never silently at launch.
- No Accessibility, Input Monitoring, Screen Recording or microphone access. Idle time and audio state come from system counters, not from watching your input or listening to audio.
- Settings (`config.json`) and the activity log (`activity.json`, last 50 events) live in `~/Library/Application Support/Unpair/`. Delete that folder to reset.

## Uninstall

Quit Unpair from its menu and switch off launch at login (`unpair --unregister-login-item` with Homebrew, or the switch in Settings). Then run `make uninstall`, which also does that step, or delete `~/Applications/Unpair.app` (and run `brew uninstall unpair` if you used Homebrew). Remove `~/Library/Application Support/Unpair/` to delete settings.

## Development

```sh
swift build
swift test
make icon       # regenerate Resources/AppIcon.icns
```

Layout: `Sources/UnpairCore` (models, rule engine, persistence), `Sources/Unpair` (SwiftUI `MenuBarExtra` popover, an AppKit window for rule editing, and the IOKit, CoreGraphics, CoreAudio and IOBluetooth adapters), `Tests/UnpairCoreTests` (swift-testing), `packaging/homebrew/unpair.rb` (tap formula).

The app target avoids SwiftUI's `@State`: in current SDKs it is a macro whose plugin only ships with Xcode, and Unpair has to build with the Command Line Tools alone.

## License

MIT, see [LICENSE](LICENSE).
