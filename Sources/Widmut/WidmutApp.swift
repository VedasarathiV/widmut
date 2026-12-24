import Sparkle
import SwiftUI
import UserNotifications

@main
struct WidmutApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var model = AppModel()
    @AppStorage("showInMenuBar") private var showInMenuBar = true

    var body: some Scene {
        // One window: reopening it from the menu bar brings back the same one.
        Window("Widmut", id: "main") {
            RootView()
                .environmentObject(model)
                .onAppear {
                    delegate.model = model
                    let defaults = UserDefaults.standard
                    if AppModel.reviewMode {
                        if let folder = defaults.string(forKey: "tour") { Tour.start(model, into: folder) }
                        if let file = defaults.string(forKey: "replayRun"), let text = try? String(contentsOfFile: file, encoding: .utf8) {
                            model.replay(defaults.string(forKey: "replayTitle") ?? "Cleaning caches", transcript: text,
                                         plan: Int64(defaults.string(forKey: "replayPlan") ?? ""))
                        }
                    }
                }
                .frame(minWidth: 1080, minHeight: 700)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {}
            // The stock About panel only shows the copyright, so the developer credit is set here.
            CommandGroup(replacing: .appInfo) {
                Button("About Widmut") { delegate.showAboutPanel() }
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { delegate.updater?.checkForUpdates(nil) }
            }
            CommandMenu("Go") {
                ForEach(Page.allCases) { page in
                    Button(page.title) { model.page = page }
                        .keyboardShortcut(page.shortcut, modifiers: .command)
                }
            }
        }

        MenuBarExtra(isInserted: $showInMenuBar) {
            TrayView(model: model, monitor: model.status, leftovers: model.leftovers)
        } label: {
            Image(nsImage: TrayIcon.image)
        }
        .menuBarExtraStyle(.window)
    }
}

extension NSApplication {
    /// The main window, not the menu bar card, a run sheet or the leftovers panel.
    var widmutWindow: NSWindow? { windows.first { $0.identifier?.rawValue.hasPrefix("main") == true } }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var signalSources: [DispatchSourceSignal] = []
    /// Set by the app once its model exists, so quitting can see a running session.
    weak var model: AppModel?
    /// Sparkle, reading the appcast on the GitHub releases. Only in a bundle that names a feed,
    /// and never in review snapshots or the demo tour.
    private(set) var updater: SPUStandardUpdaterController?
    private var trayHost: NSWindow?

    override init() {
        // Widmut keeps running with its window closed, and the saved "no windows" state would
        // start the next launch with no window at all.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true, "showInMenuBar": true])
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Started from `swift run` the binary is not an app bundle yet; make it a normal app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        UNUserNotificationCenter.current().delegate = self
        // `kill` or a logout skips applicationWillTerminate; stop Mole's processes then too.
        for sig in [SIGTERM, SIGHUP, SIGINT] {
            // A do-nothing handler, not SIG_IGN: an ignored signal is inherited by every Mole
            // process Widmut starts, while a handled one is reset to the default on exec.
            signal(sig) { _ in }
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                Mole.terminateAll()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
        scheduleSnapshot()
        if Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil, !AppModel.reviewMode {
            updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        }
        // Opened at login only to watch for deleted apps: no window until the user asks.
        let event = NSAppleEventManager.shared().currentAppleEvent
        if RemovalWatcher.enabled, event?.eventID == kAEOpenApplication,
           event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem {
            DispatchQueue.main.async { NSApp.widmutWindow?.close() }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                               withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            self?.model?.openPage?(.storage)
            completionHandler()
        }
    }

    /// The app menu's About item. The standard panel only shows the copyright, so the developer
    /// credit goes in as credits and sits under the name.
    func showAboutPanel() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let body: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let credits = NSMutableAttributedString()
        credits.append(NSAttributedString(string: "Free, open-source macOS cleaner.\n", attributes: body))
        credits.append(NSAttributedString(string: "Developed by DigiMartrix", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .link: URL(string: "https://digimartrix.com/")!,
        ]))
        credits.append(NSAttributedString(string: " · digimartrix.com", attributes: body))
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Widmut",
            .applicationVersion: version,
            .version: "",
            .credits: credits,
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    /// `-snapshot <file.png> [-snapshotDelay <seconds>]`: draws the window into a PNG without the
    /// screen (works while the Mac is locked), then quits. Used for screenshots in reviews.
    private func scheduleSnapshot() {
        guard AppModel.reviewMode else { return }
        let defaults = UserDefaults.standard
        // `-snapshotAbout 1` prints what the About panel shows, then quits.
        if defaults.bool(forKey: "snapshotAbout") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.showAboutPanel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    for window in NSApp.windows where window.isVisible {
                        var texts: [String] = []
                        func walk(_ view: NSView) {
                            if let field = view as? NSTextField {
                                let text = field.attributedStringValue.string
                                if !text.isEmpty { texts.append(text) }
                            }
                            if let text = view as? NSTextView, !text.string.isEmpty { texts.append(text.string) }
                            view.subviews.forEach(walk)
                        }
                        if let content = window.contentView { walk(content) }
                        if !texts.isEmpty { print("ABOUT \(type(of: window)): \(texts.joined(separator: " | "))") }
                    }
                    exit(0)
                }
            }
            return
        }
        guard let path = defaults.string(forKey: "snapshot") else { return }
        if defaults.bool(forKey: "snapshotTray") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let model = self.model else { return }
                let host = NSHostingView(rootView: TrayView(model: model, monitor: model.status, leftovers: model.leftovers))
                host.frame.size = host.fittingSize
                let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.contentView = host
                window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
                window.orderFrontRegardless()
                self.trayHost = window
            }
        }
        let delay = defaults.double(forKey: "snapshotDelay") > 0 ? defaults.double(forKey: "snapshotDelay") : 10
        // `-snapshotSize 1080x700` checks a layout at a given window size.
        if let size = defaults.string(forKey: "snapshotSize")?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                NSApp.widmutWindow?.setContentSize(NSSize(width: size[0], height: size[1]))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            // `-snapshotTray 1` draws the menu bar card instead of the window.
            if defaults.bool(forKey: "snapshotTray"), let host = self.trayHost?.contentView {
                host.setFrameSize(host.fittingSize)
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                Mole.terminateAll()
                exit(0)
            }
            // An open run sheet is drawn instead of the window behind it.
            let window = NSApp.widmutWindow
            if let view = (window?.attachedSheet ?? window)?.contentView,
               let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            // Not terminate: an open run sheet can hold it up, and nothing here needs saving.
            Mole.terminateAll()
            exit(0)
        }
    }

    /// A real Mole run (the run sheet) is not stopped silently: ask first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let session = MainActor.assumeIsolated({ model?.session }), !session.isFinished, session.runsMole else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Widmut is still working"
        alert.informativeText = "“\(session.title)” has not finished. Quitting stops it where it is."
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: "Stop and Quit")
        alert.buttons[1].hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) { Mole.terminateAll() }

    /// While it sits in the menu bar or offers to clean up after deleted apps, Widmut keeps running.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !RemovalWatcher.enabled && !UserDefaults.standard.bool(forKey: "showInMenuBar")
    }
}
