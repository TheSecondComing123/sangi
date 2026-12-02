import AppKit
import Carbon
import SwiftUI

enum BarFocus: String, CaseIterable {
    case input, forms, suggestions, copy, help, menu
}

enum BarKeyAction: Equatable {
    case pass, swallow, acceptOrCycle, cycle(Int), moveFocus(Int)

    static func tab(modifiers: NSEvent.ModifierFlags, focus: BarFocus, nativeNavigation: Bool) -> Self {
        if focus == .menu { return .pass }
        let direction = modifiers.contains(.shift) ? -1 : 1
        if focus == .help, modifiers.subtracting([.shift, .control]).isEmpty { return .swallow }
        if modifiers == .control { return focus == .input ? .moveFocus(1) : .pass }
        guard modifiers.subtracting(.shift).isEmpty else { return .pass }
        if nativeNavigation || focus != .input { return .moveFocus(direction) }
        return direction < 0 ? .cycle(-1) : .acceptOrCycle
    }
}

/// Owns the bar's window: shows it under the menu bar, hides it on esc, a click elsewhere, or ⌥Space again.
@MainActor
final class BarController {
    static let shared = BarController()
    nonisolated static let width: CGFloat = 680

    let model = BarModel(recentFile: BarModel.supportDirectory.appending(path: "recent.json"), defaults: .standard)
    private lazy var panel = BarPanel(model: model)

    func warmUp() {
        panel.installBar()
        model.warmUp()
    }

    func toggle() { panel.isVisible ? hide() : show() }

    func show() {
        guard let frame = NSScreen.main?.visibleFrame else { return }
        panel.summon(at: NSPoint(x: frame.midX - Self.width / 2, y: frame.maxY - frame.height * 0.2), on: frame)
    }

    func hide() { panel.orderOut(nil) }
}

/// A floating panel that takes typing without activating Sangi, so the app you were in stays active.
class BarPanel: NSPanel {
    private let model: BarModel
    private let helpUndo = UndoManager()
    private var expressionSelection: NSRange?
    private var expressionUndo: UndoManager?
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
        guard contentViewController == nil else { return }
        model.editField = { [weak self] requestedRange, replacement, beforeEdit in
            guard let self else { return false }
            let wasEditing = (firstResponder as? NSTextView)?.isFieldEditor == true
            guard let editor = focusInputEditor() else { return false }
            let source = model.input
            let wasComposing = editor.hasMarkedText()
            if wasComposing { editor.unmarkText() }
            if model.isComposing { model.isComposing = false }
            let text = editor.string
            if wasComposing, model.input != text { model.input = text }
            let range: NSRange
            if let requestedRange {
                if text == source { range = requestedRange }
                else if wasComposing, requestedRange == NSRange(location: 0, length: source.utf16.count) {
                    range = NSRange(location: 0, length: text.utf16.count)
                } else { return false } // A source-bound fix must still refer to the same text.
            } else if wasEditing {
                range = editor.selectedRange()
            } else {
                // AppKit can select all when the field regains focus.
                range = NSRange(location: text.utf16.count, length: 0)
            }
            guard text == model.input, let bounds = Range(range, in: text),
                  text[bounds] != replacement, beforeEdit(range) else { return false }
            // A pending Return may finish after its key event's undo group has closed.
            let undo = editor.undoManager
            let needsGroup = undo?.groupingLevel == 0
            if needsGroup { undo?.beginUndoGrouping() }
            defer { if needsGroup { undo?.endUndoGrouping() } }
            editor.breakUndoCoalescing()
            model.withEditorEdit(range) {
                editor.insertText(replacement, replacementRange: range)
                if model.input != editor.string { model.input = editor.string }
            }
            editor.breakUndoCoalescing()
            let offset = editor.selectedRange().location
            model.inputSelection = TextSelection(insertionPoint: String.Index(utf16Offset: offset, in: editor.string))
            return true
        }
        // SwiftUI's tint never reaches the field editor's caret, so the typeset preview hides it here.
        model.hideCaret = { [weak self] hidden in
            DispatchQueue.main.async {
                (self?.firstResponder as? NSTextView)?.insertionPointColor = hidden ? .clear : NSColor(Theme.accent)
            }
        }
        model.keepCaretVisible = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.contentView?.layoutSubtreeIfNeeded()
                guard let editor = self.firstResponder as? NSTextView, editor.isFieldEditor, !editor.hasMarkedText() else { return }
                let selection = editor.selectedRange()
                let text = editor.string as NSString
                if selection.length == 0, selection.location == text.length, text.length > 0 {
                    editor.scrollRangeToVisible(text.rangeOfComposedCharacterSequence(at: text.length - 1))
                }
                editor.scrollRangeToVisible(selection)
            }
        }
        model.fieldMatchesInput = { [weak self] in
            guard let self, let editor = firstResponder as? NSTextView, editor.isFieldEditor else { return true }
            return editor.string == model.input
        }
        model.prepareHelpField = { [weak self] entering in
            guard let self, let editor = focusInputEditor() else { return }
            editor.breakUndoCoalescing()
            if entering {
                expressionSelection = editor.selectedRange()
                helpUndo.removeAllActions()
                // AppKit shares one field editor and undo stack across both modes.
                expressionUndo = editor.undoManager
                expressionUndo?.disableUndoRegistration()
            }
        }
        model.syncHelpField = { [weak self] in self?.syncHelpField() }
        model.recordHelpEdit = { [weak self] old in
            guard let self else { return }
            helpUndo.registerUndo(withTarget: self) { panel in
                MainActor.assumeIsolated {
                    panel.model.helpQuery = old
                    panel.syncHelpField()
                }
            }
        }
        model.clearHelpField = { [weak self] in
            guard let self, model.isSearchingHelp, let editor = focusInputEditor(), !editor.hasMarkedText() else { return }
            editor.insertText("", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        }
        model.measureCardHeight = { [weak self] in
            guard let self, isVisible, frame.height > 0 else { return nil }
            return frame.height
        }
        model.isBarVisible = { [weak self] in self?.isVisible == true }
        let host = NSHostingController(rootView: BarView(model: model))
        // Size constraints make the window follow SwiftUI in the same layout pass; with preferredContentSize the
        // window caught up a frame late, and the content shifted inside the old size meanwhile.
        host.sizingOptions = [.minSize, .maxSize]
        contentViewController = host
        setContentSize(host.view.fittingSize)
    }

    private func syncHelpField() {
        let searching = model.isSearchingHelp
        defer {
            if !searching {
                expressionUndo?.enableUndoRegistration()
                expressionUndo = nil
                expressionSelection = nil
            }
        }
        guard let editor = focusInputEditor() else { return }
        let text = searching ? model.helpQuery : model.input
        let end = text.endIndex..<text.endIndex
        let selection = searching ? end : expressionSelection.flatMap { Range($0, in: text) } ?? end
        if editor.string != text {
            editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: editor.string.utf16.count), with: text)
        }
        editor.setSelectedRange(NSRange(selection, in: text))
        if searching { model.helpQuerySelection = TextSelection(range: selection) }
        else { model.inputSelection = TextSelection(range: selection) }
    }

    func summon(at point: NSPoint, on visible: NSRect? = nil) {
        installBar()
        model.dismissRecentSelection()
        model.helpIsOpen = false
        model.keyboardFocus = .input
        model.isComposing = false
        if let visible {
            let target = NSRect(origin: NSPoint(x: point.x, y: point.y - frame.height), size: frame.size)
            setFrame(Self.clamped(target, to: visible), display: false)
        } else {
            setFrameTopLeftPoint(point)
        }
        orderFrontRegardless()
        if canBecomeKey { makeKey() }
        _ = focusInputEditor()
    }

    func focusInputEditor() -> NSTextView? {
        if let editor = firstResponder as? NSTextView, editor.isFieldEditor { return editor }
        guard isVisible, let contentView, let field = Self.inputField(in: contentView),
              makeFirstResponder(field), let editor = firstResponder as? NSTextView, editor.isFieldEditor else { return nil }
        return editor
    }

    private static func inputField(in view: NSView) -> NSTextField? {
        find(in: view) { ($0 as? NSTextField).flatMap { $0.isEditable ? $0 : nil } }
    }

    private static func find<T>(in view: NSView, match: (NSView) -> T?) -> T? {
        if let found = match(view) { return found }
        for child in view.subviews {
            if let found = find(in: child, match: match) { return found }
        }
        return nil
    }

    var helpScrollView: NSScrollView? {
        guard model.helpIsOpen, model.textSize != .standard, let contentView else { return nil }
        return Self.find(in: contentView) { $0 as? NSScrollView }
    }

    /// Grows and shrinks from its top edge as lines appear under the input.
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        var rect = frameRect
        if isVisible, rect.size != frame.size { rect.origin.y = frame.maxY - rect.height }
        #if DEBUG
        if E2E.enabled { super.setFrame(rect, display: flag); return }
        #endif
        if let visible = screen?.visibleFrame { rect = Self.clamped(rect, to: visible) }
        super.setFrame(rect, display: flag)
    }

    static func clamped(_ rect: NSRect, to visible: NSRect) -> NSRect {
        var rect = rect
        rect.size.width = min(rect.width, visible.width)
        rect.size.height = min(rect.height, visible.height)
        rect.origin.x = min(max(rect.minX, visible.minX), visible.maxX - rect.width)
        rect.origin.y = min(max(rect.minY, visible.minY), visible.maxY - rect.height)
        return rect
    }

    /// Esc works throughout the bar. Completion, form and Recent keys respect IME composition.
    override func sendEvent(_ event: NSEvent) {
        let editor = firstResponder as? NSTextView
        if event.type == .keyDown, editor?.hasMarkedText() != true {
            let modifiers = event.modifierFlags.intersection(Self.shortcutModifiers)
            let focus: BarFocus = if model.helpIsOpen { .help }
                else if model.menuInitiator != nil { .menu }
                else if editor?.isFieldEditor == true { .input }
                else { model.keyboardFocus }
            if event.keyCode == kVK_Escape, modifiers.isEmpty {
                switch focus {
                case .forms, .copy, .suggestions:
                    model.dismissCompletionSurface()
                    moveFocus(to: .input)
                case .menu: break // AppKit dismisses its own tracking loop.
                default: model.escape { orderOut(nil) }
                }
                return
            }
            if model.isSearchingHelp {
                switch (Int(event.keyCode), modifiers) {
                case (kVK_UpArrow, []): model.moveHelpSelection(by: -1); return
                case (kVK_DownArrow, []): model.moveHelpSelection(by: 1); return
                case (kVK_Tab, []), (kVK_Tab, .control): model.moveHelpSelection(by: 1, wrapping: true); return
                case (kVK_Tab, .shift), (kVK_Tab, [.control, .shift]):
                    model.moveHelpSelection(by: -1, wrapping: true); return
                case (kVK_Return, []), (kVK_ANSI_KeypadEnter, []):
                    if let row = model.selectedHelpEntry { model.useHelpExample(row.template) }
                    return
                default: break
                }
            }
            if event.keyCode == kVK_Tab {
                switch BarKeyAction.tab(modifiers: modifiers, focus: focus, nativeNavigation: model.nativeKeyboardNavigation) {
                case .pass: break
                case .swallow: return
                case .acceptOrCycle:
                    if !model.acceptTabSuggestion() { _ = model.cycleForm(by: 1) }
                    return
                case .cycle(let direction):
                    _ = model.cycleForm(by: direction)
                    return
                case .moveFocus(let direction):
                    moveFocus(to: model.nextKeyboardFocus(from: focus, by: direction))
                    return
                }
            }
            if focus == .forms, modifiers.isEmpty {
                switch Int(event.keyCode) {
                case kVK_LeftArrow: _ = model.cycleForm(by: -1); return
                case kVK_RightArrow: _ = model.cycleForm(by: 1); return
                case kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter:
                    model.openMoreForms?()
                    return
                default: break
                }
            }
            if focus == .suggestions, modifiers.isEmpty {
                switch Int(event.keyCode) {
                case kVK_UpArrow: _ = model.moveSuggestion(by: -1); return
                case kVK_DownArrow: _ = model.moveSuggestion(by: 1); return
                case kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter:
                    _ = model.acceptSuggestion(model.highlightedSuggestion)
                    moveFocus(to: .input)
                    return
                default: break
                }
            }
            if focus == .copy, modifiers.isEmpty,
               [kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode)) {
                model.copyAnswer()
                return
            }
            if modifiers.isEmpty, let scroll = helpScrollView {
                let clip = scroll.contentView
                let step: CGFloat = switch Int(event.keyCode) {
                case kVK_UpArrow: -Theme.recentRowHeight * model.textSize.scale
                case kVK_DownArrow: Theme.recentRowHeight * model.textSize.scale
                case kVK_PageUp: -clip.bounds.height
                case kVK_PageDown: clip.bounds.height
                default: 0
                }
                if step != 0 {
                    var bounds = clip.bounds
                    bounds.origin.y += clip.isFlipped ? step : -step
                    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                    scroll.reflectScrolledClipView(clip)
                    return
                }
            }
            if model.helpIsOpen,
               (modifiers.isEmpty && [kVK_UpArrow, kVK_DownArrow, kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode))
                || event.keyCode == kVK_Tab && modifiers.subtracting(.shift).isEmpty) { return }
            if editor?.isFieldEditor == true {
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
        let replaced = event.type == .keyDown && !model.isSearchingHelp ? whollySelectedText(in: editor) : nil
        model.withEditorEdit(event.type == .keyDown ? editor?.selectedRange() : nil,
                             backspace: event.type == .keyDown && event.keyCode == kVK_Delete) {
            super.sendEvent(event)
        }
        if let replaced, editor?.string != replaced { model.discardPreviousAnswer() }
        let composing = (firstResponder as? NSTextView)?.hasMarkedText() == true
        if model.isComposing != composing { model.isComposing = composing }
    }

    private func moveFocus(to surface: BarFocus) {
        model.keyboardFocus = surface
        if surface == .input { _ = focusInputEditor() }
    }

    /// Development: keeps the bar up when it loses focus (set by `--show`).
    nonisolated(unsafe) static var keepOpen = false

    override func resignKey() {
        super.resignKey()
        if !Self.keepOpen { orderOut(nil) }
    }

    override func orderOut(_ sender: Any?) {
        model.cancelFormAnnouncement()
        super.orderOut(sender)
        if model.isSearchingHelp { model.helpIsOpen = false }
    }

    // A menu bar app has no Edit menu, so the text field's shortcuts are routed here (Caps Lock ignored).
    // ⌘C copies the answer unless some input text is selected.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(Self.shortcutModifiers)
        let editor = firstResponder as? NSTextView
        if modifiers == .command, [kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode)) {
            guard editor?.hasMarkedText() != true else { return super.performKeyEquivalent(with: event) }
            if !model.isSearchingHelp { model.applyFix() }
            return true
        }
        if event.keyCode == kVK_Delete, modifiers == .command, !model.helpIsOpen, editor?.hasMarkedText() != true,
           model.removeChosenRecent() { return true }
        guard modifiers.subtracting(.shift) == .command, let chars = event.charactersIgnoringModifiers?.lowercased()
        else { return super.performKeyEquivalent(with: event) }
        if chars == "?" || chars == "/" && modifiers.contains(.shift) {
            guard editor?.hasMarkedText() != true else { return super.performKeyEquivalent(with: event) }
            model.cycleHelp()
            return true
        }
        if modifiers == .command, chars == "," {
            AppDelegate.openSettings()
            return true
        }
        if modifiers == .command, chars == "q" {
            NSApp.terminate(nil)
            return true
        }
        let key = modifiers.contains(.shift) ? "⇧" + chars : chars
        if model.isSearchingHelp, key == "z" || key == "⇧z" {
            if editor?.hasMarkedText() != true {
                if key == "z" { helpUndo.undo() } else { helpUndo.redo() }
            }
            return true
        }
        let replaced = !model.isSearchingHelp && (key == "x" || key == "v") ? whollySelectedText(in: editor) : nil
        defer { if let replaced, editor?.string != replaced { model.discardPreviousAnswer() } }
        if key == "v", let editor, !editor.hasMarkedText() {
            let clipboard: ResultClipboard? = {
                #if DEBUG
                if let clipboard = model.e2eClipboard {
                    return clipboard.text.map { ResultClipboard(text: $0, data: clipboard.data) }
                }
                #endif
                return ResultClipboard(reading: .general)
            }()
            if model.isSearchingHelp {
                if let pasted = clipboard?.text { editor.insertText(Reading.singleLine(pasted), replacementRange: editor.selectedRange()) }
                return true
            }
            if let clipboard, model.input == editor.string,
               let restored = model.prepareResultPaste(clipboard, replacing: editor.selectedRange()) {
                editor.insertText(restored, replacementRange: editor.selectedRange())
                return true
            }
            let pasted = clipboard?.text
            if let pasted, model.input == editor.string,
               let guarded = model.preparePublicConditionPaste(pasted, replacing: editor.selectedRange()) {
                editor.insertText(guarded.text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                editor.setSelectedRange(NSRange(location: guarded.caret, length: 0))
                return true
            }
            if let pasted, let matrix = Reading.matrixPaste(pasted) {
                switch matrix {
                case .input(let text):
                    model.withEditorEdit(editor.selectedRange()) { editor.insertText(text, replacementRange: editor.selectedRange()) }
                case .error(let message): model.rejectPaste(message)
                }
                return true
            }
            if let pasted, pasted.contains(where: \.isNewline) {
                model.withEditorEdit(editor.selectedRange()) {
                    editor.insertText(Reading.singleLine(pasted), replacementRange: editor.selectedRange())
                }
                return true
            }
        }
        if key == "c", !model.isSearchingHelp, model.copyFromKeyboard(hasSelection: (editor?.selectedRange().length ?? 0) > 0, beep: {
            #if DEBUG
            if model.e2eClipboard != nil { return }
            #endif
            NSSound.beep()
        }) { return true }
        if key == ".", !model.isSearchingHelp, model.stop() { return true }
        let actions: [String: Selector] = ["x": #selector(NSText.cut(_:)), "c": #selector(NSText.copy(_:)), "v": #selector(NSText.paste(_:)),
                                           "a": #selector(NSText.selectAll(_:)), "z": Selector(("undo:")), "⇧z": Selector(("redo:"))]
        #if DEBUG
        if let clipboard = model.e2eClipboard, let action = actions[key] {
            if let editor {
                if key == "z" || key == "⇧z" { model.withPasteUndo(redo: key == "⇧z") { clipboard.edit(key, action: action, editor: editor) } }
                else { model.withEditorEdit(editor.selectedRange()) { clipboard.edit(key, action: action, editor: editor) } }
            }
            return true
        }
        #endif
        if let action = actions[key] {
            if key == "z" || key == "⇧z" {
                var handled = false
                model.withPasteUndo(redo: key == "⇧z") { handled = NSApp.sendAction(action, to: nil, from: self) }
                if handled { return true }
            } else {
                var handled = false
                model.withEditorEdit(editor?.selectedRange()) { handled = NSApp.sendAction(action, to: nil, from: self) }
                if handled { return true }
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    private func whollySelectedText(in editor: NSTextView?) -> String? {
        guard let editor, editor.isFieldEditor, !editor.hasMarkedText() else { return nil }
        let selection = editor.selectedRange()
        guard selection.location == 0, selection.length > 0 else { return nil }
        let text = editor.string
        return selection.length == text.utf16.count ? text : nil
    }
}
