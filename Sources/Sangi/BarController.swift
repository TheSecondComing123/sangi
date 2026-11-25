import AppKit
import SwiftUI

/// Owns the bar's window: shows it under the menu bar, hides it on esc, a click elsewhere, or ⌥Space again.
@MainActor
final class BarController {
    static let shared = BarController()
    static let width: CGFloat = 680

    let model = BarModel()

    private lazy var panel: BarPanel = {
        let panel = BarPanel()
        panel.copyAnswer = { [weak self] in self?.model.copyAnswer() ?? false }
        return panel
    }()

    func toggle() { panel.isVisible ? hide() : show() }

    func show() {
        guard let frame = NSScreen.main?.visibleFrame else { return }
        // A fresh view on every show, so its `.task` runs again and takes keyboard focus (as Maccy and Ice do).
        let host = NSHostingController(rootView: BarView(model: model, close: { [weak self] in self?.hide() }))
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        panel.setContentSize(host.view.fittingSize)   // a real size before it becomes key
        panel.setFrameTopLeftPoint(NSPoint(x: frame.midX - Self.width / 2, y: frame.maxY - frame.height * 0.2))
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    func hide() { panel.orderOut(nil) }
}

/// A floating panel that takes typing without activating Sangi, so the app you were in stays active.
final class BarPanel: NSPanel {
    var copyAnswer: (() -> Bool)?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool { true }

    /// Development: keeps the bar up when it loses focus (set by `--show`).
    nonisolated(unsafe) static var keepOpen = false

    override func resignKey() {
        super.resignKey()
        if !Self.keepOpen { orderOut(nil) }
    }

    // A menu bar app has no Edit menu, so the text field's shortcuts are routed here.
    // ⌘C copies the answer unless some input text is selected.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let key = event.charactersIgnoringModifiers else { return super.performKeyEquivalent(with: event) }
        let editor = firstResponder as? NSTextView
        if key == "c", (editor?.selectedRange().length ?? 0) == 0, copyAnswer?() == true { return true }
        let actions: [String: Selector] = ["x": #selector(NSText.cut(_:)), "c": #selector(NSText.copy(_:)), "v": #selector(NSText.paste(_:)),
                                           "a": #selector(NSText.selectAll(_:)), "z": Selector(("undo:"))]
        if let action = actions[key], NSApp.sendAction(action, to: nil, from: self) { return true }
        return super.performKeyEquivalent(with: event)
    }
}
