import Carbon
import SwiftUI

struct OpenShortcut: Equatable, Codable {
    static let standard = Self(keyCode: UInt16(kVK_Space), modifiers: NSEvent.ModifierFlags.option.rawValue, character: " ")
    static let modifierMask: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    let keyCode: UInt16
    let modifiers: UInt
    let character: String

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers).intersection(Self.modifierMask) }

    init(keyCode: UInt16, modifiers: UInt, character: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.character = character
    }

    static let modifierHint = "Include ⌥ or ⌃ in the shortcut."

    var canRegister: Bool { !flags.intersection([.control, .option]).isEmpty }

    init?(event: NSEvent) {
        let key = Self.specialKeys[Int(event.keyCode)]
        let character = key?.equivalent ?? event.charactersIgnoringModifiers?.lowercased() ?? ""
        self.init(keyCode: event.keyCode, modifiers: event.modifierFlags.rawValue, character: character)
        guard canRegister, character.count == 1 else { return nil }
    }

    private static let specialKeys: [Int: (label: String, equivalent: String)] = [
        kVK_Space: ("Space", " "), kVK_Tab: ("Tab", "\t"), kVK_Escape: ("Esc", "\u{1B}"),
        kVK_Return: ("Return", "\r"), kVK_ANSI_KeypadEnter: ("Keypad Enter", "\u{03}"),
        kVK_Delete: ("Delete", "\u{7F}"), kVK_ForwardDelete: ("Forward Delete", "\u{F728}"),
        kVK_Home: ("Home", "\u{F729}"), kVK_End: ("End", "\u{F72B}"),
        kVK_PageUp: ("Page Up", "\u{F72C}"), kVK_PageDown: ("Page Down", "\u{F72D}"),
        kVK_UpArrow: ("↑", "\u{F700}"), kVK_DownArrow: ("↓", "\u{F701}"),
        kVK_LeftArrow: ("←", "\u{F702}"), kVK_RightArrow: ("→", "\u{F703}"),
        kVK_Help: ("Help", "\u{F746}"), kVK_ANSI_KeypadClear: ("Keypad Clear", "\u{F739}"),
    ]

    func matches(_ other: Self) -> Bool { keyCode == other.keyCode && flags == other.flags }

    var label: String {
        let parts: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let symbols = parts.compactMap { flags.contains($0.0) ? $0.1 : nil }.joined()
        let literal = character.uppercased()
        let name = Self.specialKeys[Int(keyCode)]?.label ?? Self.functionName(character)
            ?? (literal.unicodeScalars.allSatisfy { !$0.properties.isWhitespace && $0.properties.generalCategory != .control && $0.properties.generalCategory != .privateUse }
                ? literal : "Key \(keyCode)")
        return symbols.isEmpty ? name : "\(symbols) \(name)"
    }

    private static func functionName(_ character: String) -> String? {
        guard let scalar = character.unicodeScalars.first, (0xF704...0xF726).contains(scalar.value) else { return nil }
        return "F\(scalar.value - 0xF703)"
    }

    var carbonModifiers: UInt32 {
        let parts: [(NSEvent.ModifierFlags, Int)] = [(.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey)]
        return UInt32(parts.reduce(0) { flags.contains($1.0) ? $0 | $1.1 : $0 })
    }

    func conflicts(with preferences: [String: Any]) -> Bool {
        preferences.values.contains {
            guard let binding = $0 as? [String: Any], binding["enabled"] as? Bool == true,
                  let value = binding["value"] as? [String: Any],
                  let params = value["parameters"] as? [Int], params.count >= 3 else { return false }
            return params[1] == Int(keyCode) && UInt(bitPattern: params[2]) & Self.modifierMask.rawValue == flags.rawValue
        }
    }

    func systemWarning(keeping current: Self) -> String {
        "macOS uses \(label). Press another, or esc to keep \(current.label)."
    }

    var registrationWarning: String { "Another app uses \(label). Press another shortcut." }
}

struct ShortcutRecorder: View {
    @ObservedObject var delegate: AppDelegate
    @State private var candidate: OpenShortcut?
    @State private var warning: String?
    @State private var monitor: Any?
    @State private var windowNumber: Int?
    @State private var systemHotKeyMode: UnsafeMutableRawPointer?

    var body: some View {
        LabeledContent {
            Button(candidate?.label ?? (monitor == nil ? delegate.shortcut.label : "Press shortcut…")) {
                if monitor == nil { start() } else { stop() }
            }
            .accessibilityLabel("Record keyboard shortcut")
            .accessibilityValue((candidate ?? delegate.shortcut).label)
        } label: {
            Text("Keyboard shortcut")
            if let warning = warning ?? delegate.shortcutWarning {
                Text(warning).foregroundStyle(Theme.warn)
            }
        }
        .onDisappear { stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if (note.object as? NSWindow)?.windowNumber == windowNumber { stop() }
        }
    }

    private func start() {
        guard let windowNumber = NSApp.keyWindow?.windowNumber else { return }
        self.windowNumber = windowNumber
        systemHotKeyMode = PushSymbolicHotKeyMode(UInt32(kHIHotKeyModeAllDisabledExceptUniversalAccess))
        delegate.recordingShortcut = { stop() }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.windowNumber == windowNumber else { return event }
            if event.keyCode == kVK_Tab, event.modifierFlags.intersection([.control, .option, .command]).isEmpty {
                stop()
                return event
            }
            if event.keyCode == kVK_Escape, event.modifierFlags.intersection(OpenShortcut.modifierMask).isEmpty {
                stop()
                return nil
            }
            guard !event.isARepeat else { return nil }
            guard let shortcut = OpenShortcut(event: event) else {
                warning = OpenShortcut.modifierHint
                return nil
            }
            if let conflict = delegate.setShortcut(shortcut) {
                candidate = shortcut
                warning = conflict
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                     userInfo: [.announcement: conflict, .priority: NSAccessibilityPriorityLevel.high.rawValue])
            } else {
                stop()
            }
            return nil
        }
    }

    private func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            delegate.recordingShortcut = nil
        }
        if let systemHotKeyMode { PopSymbolicHotKeyMode(systemHotKeyMode) }
        systemHotKeyMode = nil
        monitor = nil
        candidate = nil
        warning = nil
        windowNumber = nil
    }
}
