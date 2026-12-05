import CQalc
import Carbon
import SwiftUI
import ServiceManagement

@main
enum SangiEntry {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.first == "--worker" {
            exit(arguments.elementsEqual(["--worker", "factor"]) ? qalc_factor_worker_main() : 2)
        }
        if let path = Bundle.main.executableURL?.path { qalc_factor_worker_configure(path) }
        if Bundle.main.bundleURL.pathExtension == "app", let resources = Bundle.main.resourceURL {
            // libqalculate uses this for both global definitions and datasets loaded on demand.
            setenv("QALCULATE_DEFINITIONS_DIR", resources.appending(path: "qalculate").path, 1)
        }
        if arguments.first == "--bench" { Bench.main(arguments.dropFirst()) }
        if arguments.first == "--eval" {
            let expressions = arguments.dropFirst()
            if EvaluationCLI.isOptIn(expressions) { EvaluationCLI.run(expressions) }
            evaluate(expressions)
        }
        #if DEBUG
        if E2E.enabled { E2E.main() }
        #endif
        // Keep the cache lock even when Application Support is available so a storage failure can't split ownership.
        let fallback = URL.cachesDirectory.appending(path: "Sangi", directoryHint: .isDirectory)
        var descriptors: [Int32] = []
        defer { for descriptor in descriptors { close(descriptor) } }
        for directory in [fallback, BarModel.supportDirectory] {
            switch InstanceLock.acquire(in: directory) {
            case .owned(let descriptor): descriptors.append(descriptor)
            case .running(let pid):
                NSRunningApplication(processIdentifier: pid)?.activate()
                return
            case .unavailable: break
            }
        }
        if !descriptors.isEmpty { SangiApp.main() }
    }

    private static func evaluate(_ expressions: ArraySlice<String>) -> Never {
        guard !expressions.isEmpty else {
            FileHandle.standardError.write(Data("usage: Sangi --eval expression [expression ...]\n".utf8))
            exit(2)
        }
        Task { await EvaluationCLI.finish(evaluateExpressions(expressions)) }
        dispatchMain()
    }

    private static func evaluateExpressions(_ expressions: ArraySlice<String>) async -> Int32 {
        let engine = Engine()
        for expression in expressions {
            let answer = await engine.evaluateLegacyCLI(expression)
            if let outcome = Status.mathematicalOutcome(answer) {
                print(outcome.message)
                continue
            }
            guard !answer.isError, !answer.stopped, !answer.text.isEmpty else {
                let message = answer.message ?? "no answer"
                FileHandle.standardError.write(Data("\(expression): \(message)\n".utf8))
                return EXIT_FAILURE
            }
            print(answer.text)
        }
        return EXIT_SUCCESS
    }
}

/// The kernel tracks the owner across bundle IDs and releases the lock on exit.
enum InstanceLock {
    case owned(Int32), running(pid_t), unavailable

    static func acquire(in directory: URL) -> Self {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch { return .unavailable }
        let descriptor = open(directory.appending(path: "instance.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return .unavailable }
        let owner = qalc_lock_instance(descriptor)
        if owner == 0 { return .owned(descriptor) }
        close(descriptor)
        return owner > 0 ? .running(owner) : .unavailable
    }
}

struct SangiApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    @MainActor static let icon: NSImage = {
        // SwiftPM runs and snapshot tests have no application bundle icon, so read it
        // from the checkout above .build/. Resolved at runtime so the release binary
        // carries no build path.
        if Bundle.main.bundleURL.pathExtension != "app",
           let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            var dir = exe.deletingLastPathComponent()
            while dir.pathComponents.count > 1 {
                let url = dir.appending(path: "Sources/Sangi/Resources/Icon/AppIcon.icns")
                if let image = NSImage(contentsOf: url) { return image }
                dir = dir.deletingLastPathComponent()
            }
        }
        return NSApp.applicationIconImage
    }()

    var body: some Scene {
        Settings {
            SangiSettingsView(model: BarController.shared.model, delegate: delegate)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var shortcut: OpenShortcut
    @Published var shortcutWarning: String?
    @Published private(set) var loginEnabled = false
    @Published private(set) var loginError: String?
    @Published var showInMenuBar: Bool {
        didSet {
            defaults.set(showInMenuBar, forKey: "showInMenuBar")
            statusItem?.isVisible = showInMenuBar
        }
    }
    private let hotKeySignature = OSType(0x5347_4E49)
    private var statusItem: NSStatusItem?
    private var hotKey: EventHotKeyRef?
    private var welcome: NSPanel?
    private let defaults: UserDefaults
    var recordingShortcut: (() -> Void)?

    private let updateLogin: (Bool) throws -> Bool

    override convenience init() {
        self.init(defaults: .standard) { enabled in
            if enabled != Self.registeredAtLogin {
                if enabled { try SMAppService.mainApp.register() }
                else { try SMAppService.mainApp.unregister() }
            }
            return Self.registeredAtLogin
        }
    }

    init(defaults: UserDefaults, updateLogin: @escaping (Bool) throws -> Bool) {
        self.defaults = defaults
        self.updateLogin = updateLogin
        showInMenuBar = defaults.object(forKey: "showInMenuBar") == nil || defaults.bool(forKey: "showInMenuBar")
        let saved = defaults.data(forKey: "openShortcut").flatMap { try? JSONDecoder().decode(OpenShortcut.self, from: $0) }
        shortcut = saved.flatMap { $0.canRegister ? $0 : nil } ?? .standard
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        loginEnabled = Self.registeredAtLogin

        // Carbon hotkeys work outside Sangi without Accessibility permission.
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr else { return status }
            return MainActor.assumeIsolated {
                let delegate = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
                guard id.signature == delegate.hotKeySignature else { return OSStatus(eventNotHandledErr) }
                if let finish = delegate.recordingShortcut { finish() }
                else if let welcome = delegate.welcome { delegate.bringUp(welcome) }
                else { BarController.shared.toggle() }
                return noErr
            }
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        shortcutWarning = setShortcut(shortcut)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = MenuBarIcon.image
        item.button?.setAccessibilityLabel("Sangi")
        item.isVisible = showInMenuBar
        item.menu = statusMenu()
        statusItem = item
        if shouldShowWelcome { showWelcome() }

        BarController.shared.warmUp()

        #if DEBUG
        // Development: `Sangi --show [input] [--form decimal]` opens the bar on launch, optionally with input and a form.
        let arguments = CommandLine.arguments
        if let i = arguments.firstIndex(of: "--show") {
            let controller = BarController.shared
            if let input = arguments.dropFirst(i + 1).first, input != "--form" {
                controller.model.input = input
            }
            if let f = arguments.firstIndex(of: "--form"), let name = arguments.dropFirst(f + 1).first,
               let form = AnswerForm(idOrLegacyAlias: name) {
                controller.model.selectForLaunch(form.id)
            }
            BarPanel.keepOpen = true
            controller.show()
        }
        #endif
    }
}

extension AppDelegate {
    func setShortcut(_ candidate: OpenShortcut) -> String? {
        guard candidate.canRegister else { return OpenShortcut.modifierHint }
        let systemKeys = UserDefaults.standard.persistentDomain(forName: "com.apple.symbolichotkeys")?["AppleSymbolicHotKeys"]
            as? [String: Any] ?? [:]
        if candidate.conflicts(with: systemKeys) { return candidate.systemWarning(keeping: shortcut) }
        if candidate.matches(shortcut), hotKey != nil { return nil }
        var reference: EventHotKeyRef?
        let id = EventHotKeyID(signature: hotKeySignature, id: UInt32(candidate.keyCode) | (candidate.carbonModifiers << 16))
        guard RegisterEventHotKey(UInt32(candidate.keyCode), candidate.carbonModifiers, id,
                                  GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &reference) == noErr,
              let reference else { return candidate.registrationWarning }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = reference
        shortcut = candidate
        defaults.set(try? JSONEncoder().encode(candidate), forKey: "openShortcut")
        shortcutWarning = nil
        statusItem?.menu = statusMenu()
        return nil
    }

    private static var registeredAtLogin: Bool {
        [.enabled, .requiresApproval].contains(SMAppService.mainApp.status)
    }

    func setLogin(_ enabled: Bool) {
        loginError = nil
        do {
            loginEnabled = try updateLogin(enabled)
        } catch {
            loginError = error.localizedDescription
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        loginEnabled = Self.registeredAtLogin
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let welcome { bringUp(welcome) }
        else { Self.openSettings() }
        return false
    }

    @objc private func openBar() {
        if let welcome { bringUp(welcome) }
        else { BarController.shared.show() }
    }

    @objc private func openHelp() {
        openBar()
        if welcome == nil { BarController.shared.model.helpIsOpen = true }
    }

    @objc private func openPreferences() { Self.openSettings() }
    @objc private func resetBarPosition() { BarController.shared.resetPosition() }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        BarController.shared.screensChanged()
    }

    static func openSettings() {
        #if DEBUG
        if E2E.enabled { return }
        #endif
        NSApp.activate()
        // Use the command SwiftUI installs for its Settings scene, including when the status item is hidden.
        let appMenu = NSApp.mainMenu?.items.first?.submenu
        guard let item = appMenu?.items.first(where: { $0.keyEquivalent == "," && $0.keyEquivalentModifierMask == .command }),
              let action = item.action else { return }
        NSApp.sendAction(action, to: item.target, from: item)
    }

    @objc private func showAbout() {
        let credits = NSMutableAttributedString(string: "Sangi is licensed under GPL-3.0-or-later.\nUses libqalculate, GMP and MPFR.")
        if let licenses = Bundle.main.url(forResource: "Licenses", withExtension: nil) {
            credits.append(NSAttributedString(string: "\nLicenses and source", attributes: [.link: licenses]))
        }
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Sangi",
            .applicationIcon: SangiApp.icon,
            .credits: credits,
        ])
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func statusMenu() -> NSMenu {
        let menu = NSMenu()
        let open = menu.addItem(withTitle: "Open Sangi", action: #selector(openBar), keyEquivalent: shortcut.character)
        open.keyEquivalentModifierMask = shortcut.flags
        open.target = self
        menu.addItem(withTitle: "Reset Bar Position", action: #selector(resetBarPosition), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Sangi Help", action: #selector(openHelp), keyEquivalent: "?").target = self
        if let shortcutWarning {
            menu.addItem(withTitle: shortcutWarning, action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(openPreferences), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "About Sangi", action: #selector(showAbout), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Sangi", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        return menu
    }

    var shouldShowWelcome: Bool { !defaults.bool(forKey: "didFinishWelcome") }

    func finishWelcome(launchAtLogin: Bool) -> Bool {
        guard shouldShowWelcome else { return true }
        if launchAtLogin || loginEnabled {
            setLogin(launchAtLogin)
            guard loginError == nil else { return false }
        }
        defaults.set(true, forKey: "didFinishWelcome")
        return true
    }

    private func showWelcome() {
        let host = NSHostingController(rootView: FirstLaunchView(delegate: self) { [weak self] launchAtLogin in
            guard let self, finishWelcome(launchAtLogin: launchAtLogin) else { return }
            welcome?.close()
            welcome = nil
            BarController.shared.show()
        })
        host.sizingOptions = [.preferredContentSize]
        let panel = NSPanel(contentViewController: host)
        panel.styleMask = [.titled, .fullSizeContentView]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false  // panels hide when the app is inactive, and a fresh launch may not be frontmost
        panel.isMovableByWindowBackground = true
        panel.title = "Welcome to Sangi"
        panel.setContentSize(host.view.fittingSize)
        panel.center()
        welcome = panel
        bringUp(panel)
    }

    /// An agent app launched in the background isn't granted activation, so order the window up regardless.
    func bringUp(_ window: NSWindow) {
        NSApp.activate()
        window.orderFrontRegardless()
        window.makeKey()
    }
}
