import Carbon
import SwiftUI

@main
struct SangiApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra("Sangi", systemImage: "equal.square") {
            Button("Open Bar") { BarController.shared.toggle() }
            Divider()
            Button("Quit Sangi") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hotKey: EventHotKeyRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        // ⌥Space, system-wide. Carbon hot keys need no Accessibility permission.
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            MainActor.assumeIsolated { BarController.shared.toggle() }
            return noErr
        }, 1, &spec, nil, nil)
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), EventHotKeyID(signature: OSType(0x5347_4E49), id: 1),
                            GetApplicationEventTarget(), 0, &hotKey)

        BarController.shared.model.warmUp()

        #if DEBUG
        // Development: `Sangi --show [input] [--form decimal]` opens the bar on launch, optionally with input and a form.
        if let i = CommandLine.arguments.firstIndex(of: "--show") {
            if i + 1 < CommandLine.arguments.count { BarController.shared.model.input = CommandLine.arguments[i + 1] }
            if let f = CommandLine.arguments.firstIndex(of: "--form"), f + 1 < CommandLine.arguments.count,
               let form = (0...6).compactMap(AnswerForm.init(rawValue:)).first(where: { $0.title.lowercased() == CommandLine.arguments[f + 1] }) {
                BarController.shared.model.select(form)
            }
            BarPanel.keepOpen = true
            BarController.shared.show()
        }
        #endif
    }
}
