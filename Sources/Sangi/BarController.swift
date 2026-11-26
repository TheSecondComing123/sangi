import AppKit
import Carbon
import SwiftUI

/// Owns the bar's window: shows it under the menu bar, hides it on esc, a click elsewhere, or ⌥Space again.
@MainActor
final class BarController {
    static let shared = BarController()
    static let width: CGFloat = 680

    let model = BarModel(recentFile: URL.applicationSupportDirectory.appending(path: "Sangi/recent.json"))
    private lazy var panel = BarPanel(model: model)

    func toggle() { panel.isVisible ? hide() : show() }

    func show() {
        guard let frame = NSScreen.main?.visibleFrame else { return }
        panel.installBar()
        panel.setFrameTopLeftPoint(NSPoint(x: frame.midX - Self.width / 2, y: frame.maxY - frame.height * 0.2))
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    func hide() { panel.orderOut(nil) }
}

/// A floating panel that takes typing without activating Sangi, so the app you were in stays active.
final class BarPanel: NSPanel {
    private let model: BarModel
    private static let shortcutModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]

    init(model: BarModel) {
        self.model = model
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool {
        #if DEBUG
        if E2E.enabled { return false }   // e2e must never take the keyboard from whoever is at the Mac
        #endif
        return true
    }

    func installBar() {
        model.dismissRecentSelection()
        model.evaluate()
        // A fresh view on every show, so its task runs again and takes keyboard focus.
        makeFirstResponder(nil)
        let host = NSHostingController(rootView: BarView(model: model))
        host.sizingOptions = [.preferredContentSize]
        contentViewController = host
        setContentSize(host.view.fittingSize)
    }

    /// Grows and shrinks from its top edge as lines appear under the input.
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        var rect = frameRect
        if isVisible, rect.size != frame.size { rect.origin.y = frame.maxY - rect.height }
        super.setFrame(rect, display: flag)
    }

    /// Esc works throughout the bar. Completion, form and Recent keys respect IME composition.
    override func sendEvent(_ event: NSEvent) {
        let editor = firstResponder as? NSTextView
        if event.type == .keyDown, editor?.hasMarkedText() != true {
            let modifiers = event.modifierFlags.intersection(Self.shortcutModifiers)
            if event.keyCode == kVK_Escape, modifiers.isEmpty {
                model.escape { orderOut(nil) }
                return
            }
            if editor?.isFieldEditor == true {
                if event.keyCode == kVK_Tab, modifiers.subtracting(.shift).isEmpty {
                    if !model.acceptSuggestion() { _ = model.cycleForm(by: modifiers.contains(.shift) ? -1 : 1) }
                    return
                }
                if modifiers.isEmpty {
                    switch Int(event.keyCode) {
                    case kVK_Return, kVK_ANSI_KeypadEnter: model.submit(); return
                    case kVK_UpArrow: if model.moveSuggestion(by: -1) || model.moveRecent(by: -1) { return }
                    case kVK_DownArrow: if model.moveSuggestion(by: 1) || model.moveRecent(by: 1) { return }
                    case kVK_Delete: if model.removeChosenRecent() { return }
                    default: break
                    }
                }
            }
        }
        super.sendEvent(event)
    }

    /// Development: keeps the bar up when it loses focus (set by `--show`).
    nonisolated(unsafe) static var keepOpen = false

    override func resignKey() {
        super.resignKey()
        if !Self.keepOpen { orderOut(nil) }
    }

    // A menu bar app has no Edit menu, so the text field's shortcuts are routed here (Caps Lock ignored).
    // ⌘C copies the answer unless some input text is selected.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(Self.shortcutModifiers)
        let editor = firstResponder as? NSTextView
        if event.keyCode == kVK_Delete, modifiers == .command, editor?.hasMarkedText() != true,
           model.removeChosenRecent() { return true }
        guard modifiers.subtracting(.shift) == .command, let chars = event.charactersIgnoringModifiers?.lowercased()
        else { return super.performKeyEquivalent(with: event) }
        let key = modifiers.contains(.shift) ? "⇧" + chars : chars
        if key == "c", (editor?.selectedRange().length ?? 0) == 0, model.copyAnswer() { return true }
        if key == ".", model.stop() { return true }
        let actions: [String: Selector] = ["x": #selector(NSText.cut(_:)), "c": #selector(NSText.copy(_:)), "v": #selector(NSText.paste(_:)),
                                           "a": #selector(NSText.selectAll(_:)), "z": Selector(("undo:")), "⇧z": Selector(("redo:"))]
        #if DEBUG
        if let clipboard = model.e2eClipboard, let action = actions[key] {
            if let editor { clipboard.edit(key, action: action, editor: editor) }
            return true
        }
        #endif
        if let action = actions[key], NSApp.sendAction(action, to: nil, from: self) { return true }
        return super.performKeyEquivalent(with: event)
    }
}
