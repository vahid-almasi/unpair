import AppKit
import ServiceManagement
import SwiftUI
import UnpairCore
import UserNotifications

/// Entry point. Command line flags print or change something and exit; otherwise the menu bar app starts.
/// `--status` prints what Unpair sees, `--version` the version, and `--unregister-login-item` removes
/// the launch at login entry (run it before uninstalling).
@main
enum Main {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--version") {
            let info = Bundle.main.infoDictionary
            print("Unpair \(info?["CFBundleShortVersionString"] as? String ?? "dev") (\(info?["CFBundleVersion"] as? String ?? "0"))")
            exit(0)
        }
        if args.contains("--unregister-login-item") {
            do {
                try SMAppService.mainApp.unregister()
                print("Launch at login is off")
            } catch {
                // Not registered is the common case and fine.
                print("Launch at login was not on (\(error.localizedDescription))")
            }
            exit(0)
        }
        if args.contains("--status") {
            MainActor.assumeIsolated { printStatus() }
            exit(0)
        }
        UnpairApp.main()
    }
}

struct UnpairApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuPopover(model: appDelegate.model, openSettings: { appDelegate.showSettings(device: $0) })
        } label: {
            MenuBarLabel(state: appDelegate.model.icon)
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuBarLabel: View {
    @ObservedObject var state: MenuBarIconState

    var body: some View {
        Image(systemName: state.needsSetup ? "exclamationmark.circle" : state.paused ? "pause.circle" : "headphones")
            .accessibilityLabel(state.needsSetup ? "Unpair (needs Bluetooth access)" : state.paused ? "Unpair (paused)" : "Unpair")
    }
}

/// Owns the model and the AppKit rule-editing window (deliberately not a SwiftUI `Settings` scene,
/// which a MenuBarExtra-only app cannot open reliably).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    let model = AppModel()
    private var settingsWindow: NSWindow?
    private let selection = SettingsSelection()

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        Notifier.registerCategory()
        model.start()
        let args = CommandLine.arguments
        if args.contains("--settings") { showSettings(device: nil) }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let dir = URL(fileURLWithPath: args[i + 1])
            // Verification mode: press the onboarding button programmatically.
            if model.bluetoothAccess == .notDetermined { model.requestBluetoothAccess() }
            waitForAccess(deadline: Date().addingTimeInterval(30)) {
                DebugSnapshot.run(into: dir, delegate: self)
            }
        }
    }

    /// Show the banner even while Unpair's own window is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        let address = response.notification.request.content.userInfo["address"] as? String
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                switch action {
                case Notifier.reconnectAction: if let address { self.model.reconnectNow(address) }
                case Notifier.pauseAction: self.model.pause(for: 3600)
                default: self.showSettings(device: address)
                }
            }
            completionHandler()
        }
    }

    /// Snapshot mode: wait while the Bluetooth permission prompt is open (at most until `deadline`).
    private func waitForAccess(deadline: Date, then: @escaping @MainActor () -> Void) {
        if model.bluetoothAccess != .requesting || Date() > deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MainActor.assumeIsolated { then() } }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.waitForAccess(deadline: deadline, then: then) }
    }

    func showSettings(device address: String?) {
        // Close the menu bar popover first: it is the key window while its gear or a row is clicked.
        if let popover = NSApp.keyWindow, popover !== settingsWindow { popover.orderOut(nil) }
        if let address { selection.pane = .device(address) }
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView(model: model, selection: selection))
            let window = NSWindow(contentViewController: host)
            window.title = "Unpair"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.toolbarStyle = .unified
            window.setContentSize(NSSize(width: 800, height: 660))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            settingsWindow = window
        }
        model.refreshLoginItem()
        // A menu bar app has no Dock icon; while its window is open it behaves like a normal app, so the
        // window shows up in Cmd-Tab and Mission Control. `windowWillClose` switches back.
        NSApp.setActivationPolicy(.regular)
        if #available(macOS 14, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === settingsWindow else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    func selectPane(_ pane: SettingsPane) {
        selection.pane = pane
    }

    var settingsWindowFrameView: NSView? {
        settingsWindow?.contentView?.superview ?? settingsWindow?.contentView
    }
}

/// `Unpair --status` prints devices and signals as seen by the app. Handy for debugging.
@MainActor
func printStatus() {
    let devices = BluetoothService().pairedDevices()
    let provider = SignalProvider()
    let s = provider.current(devices: devices)
    let config = ConfigStore(directory: ConfigStore.defaultDirectory).loadConfig()
    print("Signals: idle=\(Int(s.userIdleSeconds))s fallbackAudio=\(s.audioPlaying) lidClosed=\(s.lidClosed) hasLid=\(provider.hasLid()) screenLocked=\(s.screenLocked) displayAsleep=\(s.displayAsleep) minuteOfDay=\(s.minuteOfDay)")
    print("Non-Bluetooth input: keyboard=\(s.otherKeyboardAvailable) pointer=\(s.otherPointerAvailable)")
    print("Paired devices (\(devices.count)):")
    for d in devices {
        let managed = config.device(d.address)?.managed == true ? "managed" : "-"
        let kind = (d.isLowEnergyOnly ? "ble" : d.kind.rawValue).padding(toLength: 5, withPad: " ", startingAt: 0)
        var audio = s.deviceAudioRunning[d.address].map { $0 ? " audio-running" : " audio-idle" } ?? ""
        if let holders = provider.audioHolders[d.address], !holders.isEmpty {
            audio += " (" + holders.map { "\($0.name) [\($0.key)]" }.joined(separator: ", ") + ")"
        }
        if provider.unmatchedAudio.contains(d.address) { audio = " audio-unknown (no CoreAudio output, using fallback)" }
        print("  \(d.address)  \(kind)  \(d.isConnected ? "connected    " : "not connected")  \(managed)  \(d.name)\(audio)")
    }
}
