import AppKit
import Carbon
import OSLog
import SwiftUI

enum BarFocus: String, CaseIterable {
    case input, readings, forms, suggestions, copy, help, menu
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
        guard let display = BarDisplay.current() else { return }
        panel.summon(on: display)
    }

    func hide() { panel.orderOut(nil) }
    func resetPosition() { panel.resetPosition() }
    func screensChanged() { panel.refreshDisplay() }
}

/// A floating panel that takes typing without activating Sangi, so the app you were in stays active.
class BarPanel: NSPanel {
    private let model: BarModel
    private let helpUndo = UndoManager()
    private var expressionSelection: NSRange?
    private var expressionUndo: UndoManager?
    private static let log = Logger(subsystem: "Sangi", category: "BarPanel")
    private static let shortcutModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
    private var placement: (display: BarDisplay, anchor: BarPosition?)?
    private var cardSize: CGSize = .zero
    private var drag: (start: CGPoint, display: BarDisplay)?

    init(model: BarModel) {
        self.model = model
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        // The launcher takes typing for its whole lifetime, including clicks on the hosted paper.
        becomesKeyOnlyIfNeeded = false
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        // The panel never activates the app, so tooltips need this to show at all.
        allowsToolTipsWhenApplicationIsInactive = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
        title = "Sangi"
        isMovable = true
        isMovableByWindowBackground = false
    }

    override var canBecomeKey: Bool { true }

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
        model.resetBarPosition = { [weak self] in self?.resetPosition() }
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

    func summon(on display: BarDisplay) {
        model.barWidth = min(BarController.width, display.visible.width)
        model.barVisibleHeight = display.visible.height
        installBar()
        let anchor = model.barPositions.savedPosition(for: display.id, mode: model.barPositionMode)
        place(at: anchor, on: display)
        reveal()
    }

    /// Offscreen placement for benchmarks and the snapshot harness.
    func summon(at point: NSPoint) {
        installBar()
        placement = nil
        model.barWidth = BarController.width
        model.barVisibleHeight = nil
        super.setFrameTopLeftPoint(point)
        reveal()
    }

    private func reveal() {
        model.dismissRecentSelection()
        model.helpIsOpen = false
        model.keyboardFocus = .input
        model.isComposing = false
        orderFrontRegardless()
        if canBecomeKey { makeKey() }
        _ = focusInputEditor()
    }

    func resetPosition(onlyCurrentDisplay: Bool = false) {
        drag = nil
        if onlyCurrentDisplay {
            if let id = placement?.display.id { model.barPositions.reset(display: id) }
        } else {
            model.barPositions.resetAll()
        }
        guard isVisible, let display = placement?.display else { return }
        place(at: nil, on: display.refreshed())
    }

    func refreshDisplay() {
        guard isVisible, drag == nil, let placement else { return }
        let screens = NSScreen.screens
        let display = screens.lazy.map(BarDisplay.init(screen:))
            .first { $0.id != nil && $0.id == placement.display.id }
            ?? screens.first { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }.map(BarDisplay.init(screen:))
            ?? BarDisplay.current()
        guard let display, display != placement.display else { return }
        let anchor = display.id == placement.display.id
            ? placement.anchor
            : model.barPositions.savedPosition(for: display.id, mode: model.barPositionMode)
        place(at: anchor, on: display)
    }

    private func place(at anchor: BarPosition?, on display: BarDisplay) {
        updatePlacement(anchor, on: display)
        let rect = placedFrame(anchor, on: display)
        if rect != frame { super.setFrame(rect, display: false) }
    }

    private func updatePlacement(_ anchor: BarPosition?, on display: BarDisplay) {
        placement = (display, anchor)
        let width = min(BarController.width, display.visible.width)
        if model.barWidth != width { model.barWidth = width }
        if model.barVisibleHeight != display.visible.height { model.barVisibleHeight = display.visible.height }
    }

    private func placedFrame(_ anchor: BarPosition?, on display: BarDisplay) -> CGRect {
        let position = BarPosition.resolved(anchor, in: display.visible, width: BarController.width)
        return position.frame(size: CGSize(width: BarController.width, height: cardSize.height), in: display.visible)
    }

    func drag(to topLeft: CGPoint, pointer: CGPoint) {
        guard isVisible, let placement else { return }
        // Let the paper cross the seam under the pointer. Choose the display by the card's centre
        // and clamp on release so a drag near an edge doesn't jump by a whole window width.
        let centre = CGPoint(x: topLeft.x + frame.width / 2, y: topLeft.y - frame.height / 2)
        let display = displayContaining(centre) ?? displayContaining(pointer) ?? drag?.display ?? placement.display
        drag = (drag?.start ?? CGPoint(x: frame.minX, y: frame.maxY), display)
        let proposed = BarPosition(topLeft: topLeft, in: display.visible)
        let snap = proposed.snapped(to: .standard(in: display.visible, width: frame.width))
        let aligned = snap.position.topLeft(in: display.visible)
        let horizontal = snap.horizontal && abs(aligned.x - frame.minX) >= 0.5
        let vertical = snap.vertical && abs(aligned.y - frame.maxY) >= 0.5
        let rect = CGRect(x: aligned.x, y: aligned.y - frame.height, width: frame.width, height: frame.height)
        if rect != frame { super.setFrame(rect, display: false) }
        if isKeyWindow && (horizontal || vertical) {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    func finishDrag() {
        guard let drag else { return }
        self.drag = nil
        let topLeft = CGPoint(x: frame.minX, y: frame.maxY)
        guard let placement, topLeft != drag.start || drag.display != placement.display else { return }
        guard let display = drag.display.connected(near: topLeft) else { return }
        move(to: topLeft, on: display)
    }

    private func rememberPosition() {
        guard isVisible, model.barPositionMode == .remember, let placement,
              let anchor = placement.anchor, let id = placement.display.id else { return }
        model.barPositions.save(anchor, for: id)
    }

    private func displayContaining(_ point: CGPoint) -> BarDisplay? {
        NSScreen.screens.first { $0.frame.contains(point) }.map(BarDisplay.init(screen:))
    }

    private func move(to topLeft: CGPoint, on display: BarDisplay) {
        let requested = BarPosition(topLeft: topLeft, in: display.visible)
        let rect = requested.frame(size: CGSize(width: BarController.width, height: cardSize.height), in: display.visible)
        place(at: BarPosition(topLeft: CGPoint(x: rect.minX, y: rect.maxY), in: display.visible), on: display)
        rememberPosition()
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
        guard model.helpIsOpen, let contentView else { return nil }
        return Self.find(in: contentView) { $0 as? NSScrollView }
    }

    /// Grows and shrinks from its top edge as lines appear under the input.
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        // A resize may be clamped at the bottom. Keep the requested top edge for the next layout.
        if drag == nil, let placement {
            let display = placement.display.refreshed()
            if display != placement.display { updatePlacement(placement.anchor, on: display) }
            cardSize = frameRect.size
            super.setFrame(placedFrame(placement.anchor, on: display), display: flag)
            return
        }
        cardSize = frameRect.size
        var rect = frameRect
        if isVisible, drag != nil || rect.size != frame.size {
            rect.origin.y = frame.maxY - rect.height
            if drag != nil { rect.origin.x = frame.minX }
        }
        super.setFrame(rect, display: flag)
    }

    override func setAccessibilityFrame(_ newFrame: NSRect) {
        // AXPosition sets the frame with its existing size. This panel has a content-driven size.
        guard newFrame.size == frame.size else { return }
        setFrameOrigin(newFrame.origin)
    }

    override func setFrameOrigin(_ point: NSPoint) {
        guard isVisible, drag == nil, let placement
        else {
            super.setFrameOrigin(point)
            return
        }
        let centre = CGPoint(x: point.x + frame.width / 2, y: point.y + frame.height / 2)
        move(to: CGPoint(x: point.x, y: point.y + frame.height),
             on: displayContaining(centre) ?? placement.display)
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
                case .readings, .forms, .copy, .suggestions:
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
            if focus == .readings, modifiers.isEmpty,
               [kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode)) {
                model.openReadings?()
                return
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
        if !Self.keepOpen {
            Self.log.debug("Bar resigned key; ordering out")
            orderOut(nil)
        }
    }

    override func orderOut(_ sender: Any?) {
        drag = nil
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
