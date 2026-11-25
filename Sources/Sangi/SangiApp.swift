import Carbon
import SwiftUI

@main
enum SangiEntry {
    @MainActor
    static func main() {
        #if DEBUG
        if E2E.enabled { E2E.main() }
        #endif
        SangiApp.main()
    }
}

struct SangiApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra("Sangi", systemImage: "equal.square") {
            @Bindable var model = BarController.shared.model
            Button("Open Bar") { BarController.shared.toggle() }
            if delegate.shortcutUnavailable { Text("⌥Space unavailable") }
            Divider()
            Toggle("Keep Recent", isOn: $model.keepRecent)
            Button("Clear Recent…") { confirmClearRecent(model) }
                .disabled(model.recent.isEmpty)
            Divider()
            Button("Quit Sangi") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
    }

    private func confirmClearRecent(_ model: BarModel) {
        let count = model.recent.count
        let alert = NSAlert()
        alert.messageText = "Clear Recent?"
        alert.informativeText = "This removes the \(count) \(count == 1 ? "line" : "lines") you kept on this Mac. It can't be undone."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Clear Recent").hasDestructiveAction = true
        NSApp.activate()
        if alert.runModal() == .alertSecondButtonReturn { model.clearRecent() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var shortcutUnavailable = false
    private var hotKey: EventHotKeyRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        // ⌥Space, system-wide. Carbon hot keys need no Accessibility permission.
        // Exclusive, so another app's ⌥Space and the bar never both open; the menu says so when it's taken.
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            MainActor.assumeIsolated { BarController.shared.toggle() }
            return noErr
        }, 1, &spec, nil, nil)
        shortcutUnavailable = RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), EventHotKeyID(signature: OSType(0x5347_4E49), id: 1),
                                                  GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &hotKey) != noErr

        BarController.shared.model.warmUp()

        #if DEBUG
        // Development: `Sangi --show [input] [--form decimal]` opens the bar on launch, optionally with input and a form.
        let arguments = CommandLine.arguments
        if let i = arguments.firstIndex(of: "--show") {
            let controller = BarController.shared
            if let input = arguments.dropFirst(i + 1).first, input != "--form" {
                controller.model.input = input
            }
            if let f = arguments.firstIndex(of: "--form"), let name = arguments.dropFirst(f + 1).first,
               let form = AnswerForm.allCases.first(where: { $0.title.lowercased() == name.lowercased() }) {
                controller.model.select(form)
            }
            BarPanel.keepOpen = true
            controller.show()
        }
        #endif
    }
}
