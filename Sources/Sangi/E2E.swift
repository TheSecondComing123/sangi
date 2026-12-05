#if DEBUG
import CQalc
import AppKit
import Carbon
import CryptoKit
import SwiftUI

/// Runs before SwiftUI's app entry point, so there is no status item or global shortcut.
@MainActor
final class E2E {
    nonisolated static let enabled = CommandLine.arguments.dropFirst().first == "--e2e"
    nonisolated static let snapshotScale: CGFloat = 2
    // Visible height of the reference display used for the large-text Help snapshots.
    static let helpScreenHeight: CGFloat = 1073
    static var viewRecorder: ViewRecorder?
    static var glyphRecorder: GlyphRecorder?
    static var measuresCaret = false
    static var formTracks: [Int: CGRect] = [:]
    static var formSlot = CGRect.zero
    private static let caretRegions = ["caret", "input-math", "field-baseline", "math-baseline", "prompt-baseline", "answer-baseline"]

    private let clipboard = Clipboard()
    private let model: BarModel
    private let panel: SnapshotPanel
    private var flintHold: FlintHold?
    private var seedTasks: [Task<Answer, Never>] = []
    private var mouseEventNumber = 0
    private var reportedUnnumberedWindow = false

    private let factorWorkerProbe: FactorWorkerProbe?

    private init(recentFile: URL, holdsFactorWorker: Bool, clock: @escaping @Sendable () -> Date) {
        factorWorkerProbe = holdsFactorWorker ? FactorWorkerProbe() : nil
        let suite = "Sangi.e2e.\(UUID())"
        model = BarModel(recentFile: recentFile, defaults: UserDefaults(suiteName: suite)!,
                         engine: Engine(clock: clock, factorWorkerProbe: factorWorkerProbe))
        panel = SnapshotPanel(model: model)
        model.e2eClipboard = clipboard
        defaultsSuite = suite
    }

    static func main() -> Never {
        let args = Array(CommandLine.arguments.dropFirst())
        guard (args.count == 4 || args.count == 6), args[2] == "--out",
              args.count == 4 || (args[4] == "--appearance" && ["light", "dark"].contains(args[5])) else {
            fail("usage: Sangi --e2e <scenario.json> --out <dir> [--appearance light|dark]")
        }
        let scenario = URL(fileURLWithPath: args[1])
        let output = URL(fileURLWithPath: args[3], isDirectory: true)
        let appearance: NSAppearance.Name = args.last == "dark" && args.count == 6 ? .darkAqua : .aqua
        // One scroller style whether or not a mouse is attached.
        UserDefaults.standard.setVolatileDomain(["AppleShowScrollBars": "WhenScrolling"], forName: UserDefaults.argumentDomain)
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.prohibited)
        Task {
            do {
                let steps = try JSONSerialization.jsonObject(with: Data(contentsOf: scenario))
                guard var steps = steps as? [[String: Any]], !steps.isEmpty else {
                    throw Failure("expected a nonempty JSON list of steps")
                }
                let frozenDay: Date?
                if let clock = steps.first?["clock"] as? String {
                    guard let day = CivilDate(iso: clock[...]), steps.first?.count == 1, steps.count > 1 else {
                        throw Failure("a scenario clock needs an ISO date and at least one step")
                    }
                    frozenDay = Date(timeIntervalSince1970: Double(day.day) * 86_400)
                    steps.removeFirst()
                } else {
                    frozenDay = nil
                }
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                let scratch = output.appending(path: ".scratch-\(UUID())")
                defer { try? FileManager.default.removeItem(at: scratch) }
                let test = E2E(recentFile: scratch.appending(path: "recent.json"),
                               holdsFactorWorker: steps.contains { ($0["wait"] as? String) == "worker" },
                               clock: { frozenDay ?? Date() })
                defer { UserDefaults.standard.removePersistentDomain(forName: test.defaultsSuite) }
                try await test.run(steps, output: output, appearance: appearance)
            } catch {
                fail("\(scenario.lastPathComponent): \(error)")
            }
            finish(EXIT_SUCCESS)
        }
        app.run()
        fail("application event loop ended early")
    }

    private func run(_ steps: [[String: Any]], output: URL, appearance: NSAppearance.Name) async throws {
        if steps.contains(where: { $0["measureViews"] != nil || $0["measureResize"] != nil }) {
            Self.viewRecorder = ViewRecorder()
        }
        Self.measuresCaret = steps.contains { $0["measureCaret"] != nil }
        let visibleRegions = steps.flatMap { step -> [String] in
            let capture = step["snap"] as? [String: Any]
            let expect = (step["expect"] ?? capture?["expect"]) as? [String: Any]
            return ["answer", "input"].filter { expect?["visible\($0.capitalized)Glyphs"] != nil }
        }
        let glyphRegions = steps.flatMap { ($0["measureGlyphs"] as? [String: Any])?["keep"] as? [String] ?? [] }
            + (Self.measuresCaret ? Self.caretRegions : [])
            + visibleRegions
        if !glyphRegions.isEmpty { Self.glyphRecorder = GlyphRecorder(regions: Set(glyphRegions)) }
        NSApp.appearance = NSAppearance(named: appearance)
        panel.appearance = NSApp.appearance
        panel.alphaValue = 0
        panel.installBar()
        panel.summon(at: Self.offscreen)
        guard !NSApp.isActive, !panel.isKeyWindow else { throw Failure("test panel took system focus") }
        guard let content = panel.contentView else { throw Failure("bar has no hosting view") }
        try await eventually {
            content.layoutSubtreeIfNeeded()
            return self.panel.focusInputEditor() != nil
        } otherwise: { "could not install the input field editor" }
        let editor = panel.firstResponder as? NSTextView
        editor?.insertionPointColor = .clear
        // Synthetic keys exercise math input. Don't contact text-checking services for them.
        editor?.enabledTextCheckingTypes = 0
        editor?.isContinuousSpellCheckingEnabled = false
        editor?.isGrammarCheckingEnabled = false
        editor?.isAutomaticSpellingCorrectionEnabled = false
        let testsUndo = steps.contains { $0["key"] as? String == "cmd-z" || $0["key"] as? String == "cmd-shift-z" }
        // Synthetic edit events can share AppKit's automatic undo group.
        if testsUndo { editor?.undoManager?.groupsByEvent = false }

        defer {
            flintHold?.release()
            for task in seedTasks { task.cancel() }
        }
        var snapshots = Set<String>()
        for (index, step) in steps.enumerated() {
            do {
                guard step.count == 1, let (operation, value) = step.first else {
                    throw Failure("each step needs exactly one operation")
                }
                guard let content = panel.contentView else { throw Failure("bar has no hosting view") }
                FileHandle.standardError.write(Data("Step \(index + 1) \(operation)\n".utf8))
                switch (operation, value) {
                case ("type", let string as String):
                    try withUndoGroup(if: testsUndo && !model.isSearchingHelp) { try type(string) }
                case ("paste", let string as String):
                    _ = clipboard.write(string)
                    try withUndoGroup(if: testsUndo && !model.isSearchingHelp) { try press("cmd-v") }
                case ("key", let key as String):
                    if key.contains("cmd"), key != "cmd-.", model.pendingForm == nil {   // a shortcut acts on the settled answer (not Stop), as a person's would
                        await model.waitForEvaluation()
                    }
                    let edits = ["cmd-x", "cmd-v", "delete", "return", "tab", "esc", "cmd-return", "cmd-enter"]
                    let editsExpression = !model.isSearchingHelp && (key != "esc" || !model.helpIsOpen)
                    try withUndoGroup(if: testsUndo && edits.contains(key) && editsExpression) { try press(key) }
                    try await Task.sleep(for: .milliseconds(10))
                case ("keys", let keys as [String]) where !keys.isEmpty && keys.allSatisfy({ ["tab", "shift-tab"].contains($0) }):
                    try withUndoGroup(if: testsUndo) {
                        for key in keys { try press(key) }
                    }
                case ("insertVariable", let name as String) where model.variables.contains(where: { $0.name == name }):
                    withUndoGroup(if: testsUndo) { model.insertVariable(name) }
                case ("mark", let text as String):
                    guard let editor = panel.firstResponder as? NSTextView else { throw Failure("no input editor to mark") }
                    withUndoGroup(if: testsUndo) {
                        editor.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0),
                                             replacementRange: editor.selectedRange())
                    }
                    model.isComposing = editor.hasMarkedText()
                case ("blurInput", let blur as Bool) where blur:
                    guard panel.makeFirstResponder(nil) else { throw Failure("could not relinquish the input editor") }
                case ("wait", let value as String) where value == "idle":
                    try await Task.sleep(for: .milliseconds(25)) // let the view deliver its onChange
                    await model.waitForEvaluation()
                case ("wait", let value as String) where value == "worker":
                    try await eventually(timeout: .seconds(10)) { factorWorkerProbe?.entered == true }
                    otherwise: { "integer factor worker did not enter its held stage" }
                case ("wait", let value as String) where value == "targets":
                    await model.waitForTargetPreview()
                case ("expect", let expected as [String: Any]) where !expected.isEmpty:
                    try await eventually {
                        self.mismatches(expected).isEmpty
                    } otherwise: { self.mismatches(expected).joined(separator: "; ") }
                case ("setting", let change as [String: Any]) where change.count == 1:
                    try await changeSetting(change.first!)
                case ("chooseMore", let title as String):
                    let forms = model.beginMoreForms()
                    defer { model.dismissMoreForms() }
                    guard let form = forms.first(where: { model.title(for: $0) == title }) else {
                        throw Failure("no More item \(title)")
                    }
                    model.select(form)
                case ("measureResize", let edit as [String: String]) where edit.count == 1:
                    try await measureResize(edit.first!, withUndo: testsUndo)
                case ("measureViews", let probe as [String: Any]):
                    let mayHide = probe["mayHideWhileWorking"] as? [String] ?? []
                    guard let required = probe["keep"] as? [String],
                          mayHide.allSatisfy(required.contains),
                          let edit = probe.filter({ !["keep", "mayHideWhileWorking"].contains($0.key) }) as? [String: String],
                          edit.count == 1 else {
                        throw Failure("measureViews needs one edit and a keep list")
                    }
                    try await measureResize(edit.first!, withUndo: testsUndo, keeping: required, mayHideWhileWorking: mayHide)
                case ("measureGlyphs", let probe as [String: Any]):
                    guard let regions = probe["keep"] as? [String], !regions.isEmpty,
                          let edit = probe.filter({ $0.key != "keep" && $0.key != "held" }) as? [String: String],
                          edit.count == 1 else { throw Failure("measureGlyphs needs one edit and a keep list") }
                    try await measureResize(edit.first!, withUndo: testsUndo,
                                            glyphs: regions, whileHeld: probe["held"] as? Bool == true)
                case ("measureCaret", let mode as String) where ["plain", "typeset"].contains(mode):
                    try await measureCaret(typeset: mode == "typeset")
                case ("measureSummon", let measure as Bool) where measure:
                    try await measureSummon(cold: false)
                    try await measureSummon(cold: true)
                case ("savePosition", let offsets as [Double]) where offsets.count == 2:
                    model.barPositions.save(BarPosition(left: offsets[0], top: offsets[1]), for: Self.positionDisplayID)
                case ("summon", true as Bool):
                    panel.orderOut(nil)
                    panel.summon(on: Self.positionDisplay)
                    guard !NSApp.isActive, !panel.isKeyWindow else { throw Failure("summon took system focus") }
                case ("move", let points as [[Double]]) where points.count >= 2 && points.allSatisfy({ $0.count == 2 }):
                    try sendMouse(at: points[0], type: .leftMouseDown)
                    for point in points.dropFirst() { try sendMouse(at: point, type: .leftMouseDragged) }
                    try sendMouse(at: points.last!, type: .leftMouseUp)
                    try await Task.sleep(for: .milliseconds(10))
                case ("clickPaper", let point as [Double]) where point.count == 2:
                    guard let editor = panel.firstResponder as? NSTextView, editor.isFieldEditor else {
                        throw Failure("paper click requires a focused field editor")
                    }
                    let selection = editor.selectedRange()
                    let frame = panel.frame
                    try sendMouse(at: point, type: .leftMouseDown)
                    try await Task.sleep(for: .milliseconds(80))
                    guard panel.isVisible, panel.firstResponder === editor else {
                        throw Failure("paper press lost the bar or its input focus")
                    }
                    try sendMouse(at: point, type: .leftMouseUp)
                    try await Task.sleep(for: .milliseconds(10))
                    guard panel.isVisible, panel.firstResponder === editor, editor.selectedRange() == selection,
                          panel.frame.origin == frame.origin else {
                        throw Failure("paper click changed visibility, input selection, or position")
                    }
                case ("doubleClick", let point as [Double]) where point.count == 2:
                    for count in 1...2 {
                        try sendMouse(at: point, type: .leftMouseDown, count: count)
                        try sendMouse(at: point, type: .leftMouseUp, count: count)
                        try await Task.sleep(for: .milliseconds(10))
                    }
                case ("resetPosition", true as Bool):
                    model.resetBarPosition?()
                case ("accessibilityMove", let offsets as [Double]) where offsets.count == 2:
                    let point = BarPosition(left: offsets[0], top: offsets[1]).topLeft(in: Self.positionDisplay.visible)
                    panel.setAccessibilityFrame(CGRect(x: point.x, y: point.y - panel.frame.height,
                                                       width: panel.frame.width, height: panel.frame.height))
                case ("expectFrame", let expected as [String: Double]) where expected["left"] != nil && expected["top"] != nil:
                    try await eventually {
                        content.layoutSubtreeIfNeeded()
                        let rect = panel.frame
                        let position = BarPosition(topLeft: CGPoint(x: rect.minX, y: rect.maxY), in: Self.positionDisplay.visible)
                        return abs(position.left - expected["left"]!) <= 0.5 && abs(position.top - expected["top"]!) <= 0.5
                            && rect.height >= (expected["minHeight"] ?? 0) && Self.positionDisplay.visible.contains(rect)
                            && panel.isVisible && !panel.isKeyWindow && !NSApp.isActive
                    } otherwise: { "unexpected panel frame \(panel.frame) in \(Self.positionDisplay.visible)" }
                case ("resetScope", let reset as Bool) where reset:
                    model.resetScope()
                case ("snapWindow", let name as String):
                    guard snapshots.insert(name).inserted else { throw Failure("duplicate snapshot \(name)") }
                    try await snapshotWindow(name, to: output.appending(path: "\(name).png"))
                case ("snap", _):
                    let capture = value as? [String: Any]
                    let expected = capture?["expect"] as? [String: Any]
                    guard let name = (value as? String) ?? (capture?["name"] as? String),
                          capture == nil || expected?.isEmpty == false,
                          name.wholeMatch(of: #/(review\/)?[a-z0-9][a-z0-9-]*/#) != nil,
                          snapshots.insert(name).inserted else {
                        throw Failure("invalid or duplicate snapshot")
                    }
                    if let expected {
                        try await eventually { mismatches(expected).isEmpty }
                        otherwise: { mismatches(expected).joined(separator: "; ") }
                    }
                    // Resolve off-screen layout before giving its geometry updates a runloop to settle.
                    content.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(175)) // includes the 120 ms copy transition
                    if let expected {
                        // Layout can publish a provisional size and settle again after the copy transition.
                        try await eventually {
                            content.layoutSubtreeIfNeeded()
                            return mismatches(expected).isEmpty
                        } otherwise: { mismatches(expected).joined(separator: "; ") }
                    }
                    try snapshot(content, to: output.appending(path: "\(name).png"))
                default:
                    throw Failure("invalid \(operation) step")
                }
            } catch {
                throw Failure("step \(index + 1) \(Self.json(step)): \(error)")
            }
        }
    }

    private static let offscreen = NSPoint(x: -20_000, y: -20_000)
    private static let positionDisplayID = UUID()
    private static let positionDisplay = BarDisplay(id: positionDisplayID,
        visible: CGRect(x: offscreen.x, y: offscreen.y - 850, width: 1100, height: 850))
    private let defaultsSuite: String

    // Positions are relative to the virtual display's top-left, even after the panel moves.
    private func sendMouse(at offsets: [Double], type: NSEvent.EventType, count: Int = 1) throws {
        guard panel.isVisible, !NSApp.isActive, !panel.isKeyWindow else {
            throw Failure("expected a visible, non-key offscreen panel before \(type)")
        }
        if type == .leftMouseDown { mouseEventNumber += 1 }
        let point = BarPosition(left: offsets[0], top: offsets[1]).topLeft(in: Self.positionDisplay.visible)
        guard let event = NSEvent.mouseEvent(with: type, location: panel.convertPoint(fromScreen: point),
                                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: panel.windowNumber, context: nil, eventNumber: mouseEventNumber,
                                            clickCount: count, pressure: type == .leftMouseUp ? 0 : 1)
        else { throw Failure("could not create \(type) mouse event") }
        let deliveries = panel.mouseDeliveries
        if panel.windowNumber > 0 {
            guard event.window === panel else { throw Failure("mouse event did not resolve the test panel") }
            NSApplication.shared.sendEvent(event)
        } else {
            // The sandbox can lay out windows without registering them with the window server.
            // Exercise the normal window and hosting-view dispatch when NSApplication has no target.
            if !reportedUnnumberedWindow {
                reportedUnnumberedWindow = true
                FileHandle.standardError.write(Data("Mouse dispatch: AppKit window only (no window-server number)\n".utf8))
            }
            panel.sendEvent(event)
        }
        guard panel.mouseDeliveries == deliveries + 1 else { throw Failure("AppKit did not deliver \(type) to the panel") }
        guard panel.isVisible, !NSApp.isActive, !panel.isKeyWindow else {
            throw Failure("\(type) hid the panel or took system focus")
        }
    }

    private func measureResize(_ edit: (key: String, value: String), withUndo: Bool,
                               keeping requiredViews: [String]? = nil, mayHideWhileWorking: [String] = [],
                               glyphs: [String]? = nil,
                               whileHeld: Bool = false) async throws {
        // Record displayed sizes at each runloop turn, including asynchronous result and message delivery.
        try await Task.sleep(for: .milliseconds(50))
        let glyphRecorder = Self.glyphRecorder
        var reference: [String: [GlyphRecorder.Run]] = [:]
        if let glyphs, let glyphRecorder {
            try await eventually {
                panel.contentView?.layoutSubtreeIfNeeded()
                reference = glyphRecorder.frames(in: glyphs)
                return glyphs.allSatisfy { reference[$0]?.isEmpty == false }
            } otherwise: { "missing reference glyphs in \(glyphs.filter { reference[$0]?.isEmpty != false })" }
        }
        var frames: [CGSize] = [panel.frame.size]
        var editorWidths: [CGFloat] = []
        let recorder = Self.viewRecorder
        let before = recorder?.mounted ?? [:]
        var glyphTurns: [(held: Bool, frames: [String: [GlyphRecorder.Run]])] = []
        recorder?.begin()
        var viewEvents: [ViewRecorder.Event] = []
        func sampleViews() {
            guard let events = recorder?.drain(), !events.isEmpty else { return }
            viewEvents.append(contentsOf: events)
            let trace = events.map { "\($0.kind.rawValue) \($0.name)@\($0.token.uuidString.prefix(8))" }.joined(separator: ", ")
            FileHandle.standardOutput.write(Data("turn \(frames.count) views: \(trace)\n".utf8))
        }
        let resumesFactors = edit.key == "key" && edit.value == "cmd-return" && model.canKeepGoing
        let loop = CFRunLoopGetMain()
        guard let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue,
                                                               true, CFIndex.max, { _, _ in
            MainActor.assumeIsolated {
                frames.append(self.panel.frame.size)
                sampleViews()
                if let glyphs, let glyphRecorder {
                    glyphTurns.append((self.model.held != nil, glyphRecorder.frames(in: glyphs)))
                }
                if let editor = self.panel.firstResponder as? NSTextView {
                    editorWidths.append(editor.visibleRect.width)
                }
            }
        }) else { throw Failure("could not observe the runloop") }
        CFRunLoopAddObserver(loop, observer, .commonModes)
        defer {
            CFRunLoopRemoveObserver(loop, observer, .commonModes)
            recorder?.end()
        }
        if edit.key == "paced" {
            for character in edit.value {
                try withUndoGroup(if: withUndo) { try type(String(character)) }
                try await Task.sleep(for: .milliseconds(30))
            }
        } else {
            try withUndoGroup(if: withUndo) {
                switch edit.key {
                case "type": try type(edit.value)
                case "key": try press(edit.value)
                case "paste":
                    _ = clipboard.write(edit.value)
                    try press("cmd-v")
                default: throw Failure("invalid measured edit")
                }
            }
        }
        if !resumesFactors { await model.waitForEvaluation() }
        if requiredViews != nil { await model.waitForTargetPreview() }
        try await Task.sleep(for: .milliseconds(250))
        frames.append(panel.frame.size)
        sampleViews()
        let changes = frames.enumerated().filter { $0.offset == 0 || frames[$0.offset - 1] != $0.element }.map(\.element)
        let trace = changes.map { "\($0.width)×\($0.height)" }.joined(separator: " → ")
        let widths = editorWidths.enumerated().filter { $0.offset == 0 || editorWidths[$0.offset - 1] != $0.element }.map(\.element)
        let line = "resize \(edit.key) \(edit.value.debugDescription), \(frames.count) turns: \(trace), editor: \(widths)\n"
        FileHandle.standardOutput.write(Data(line.utf8))
        if let glyphs {
            guard !glyphTurns.isEmpty else { throw Failure("no recorded glyph turns") }
            let trace = glyphTurns.enumerated().map { turn, sample in
                "glyph turn \(turn + 1), held=\(sample.held): \(sample.frames)\n"
            }.joined()
            FileHandle.standardOutput.write(Data(trace.utf8))
            let measured = glyphTurns.filter { !whileHeld || $0.held }
            guard !measured.isEmpty else { throw Failure("no glyph turns while holding the answer") }
            for region in glyphs {
                guard let expected = reference[region], !expected.isEmpty else {
                    throw Failure("no reference glyphs in \(region)")
                }
                for (turn, sample) in measured.enumerated() {
                    let actual = sample.frames[region] ?? []
                    guard actual.count == expected.count, zip(expected, actual).allSatisfy({ $0.matches($1) }) else {
                        throw Failure("\(region) moved at sample \(turn + 1): \(expected) → \(actual)")
                    }
                }
            }
        } else if let requiredViews {
            let after = recorder?.mounted ?? [:]
            let survivingRows = Set(before.keys.filter { $0.hasPrefix("row:") && after[$0] != nil })
            let progress = viewEvents.firstIndex { $0.kind == .working }
            for name in survivingRows.union(requiredViews).sorted() {
                let removed = viewEvents.indices.filter { viewEvents[$0].name == name && viewEvents[$0].kind == .removed }
                let inserted = viewEvents.indices.filter { viewEvents[$0].name == name && viewEvents[$0].kind == .inserted }
                if let progress, mayHideWhileWorking.contains(name),
                   removed.count == 1, inserted.count == 1,
                   progress < removed[0], removed[0] < inserted[0],
                   viewEvents[removed[0]].token == before[name], viewEvents[inserted[0]].token == after[name] {
                    continue
                }
                guard let token = before[name], token == after[name], removed.isEmpty, inserted.isEmpty else {
                    throw Failure("view did not stay mounted: \(name)")
                }
            }
            if let pulse = viewEvents.first(where: { $0.kind == .enablement && survivingRows.contains($0.name) }) {
                throw Failure("surviving row toggled enablement: \(pulse.name)")
            }
            if let animation = viewEvents.first(where: { $0.kind == .animated }) {
                throw Failure("animated transaction reached \(animation.name)")
            }
        } else if changes.count > 2 {
            throw Failure("bar resized more than once: " + trace)
        }
    }

    private func measureCaret(typeset: Bool) async throws {
        try await Task.sleep(for: .milliseconds(200))
        guard let content = panel.contentView, let editor = panel.firstResponder as? NSTextView else { throw Failure("missing field editor") }
        let selection = NSRange(location: editor.selectedRange().location, length: 0)
        let screen = editor.firstRect(forCharacterRange: selection, actualRange: nil)
        let nativeRect = content.convert(panel.convertFromScreen(screen), from: nil)
        let native = CGRect(x: nativeRect.minX, y: content.isFlipped ? nativeRect.minY : content.bounds.height - nativeRect.maxY,
                            width: nativeRect.width, height: nativeRect.height)
        let frames = Self.glyphRecorder?.frames(in: Self.caretRegions) ?? [:]
        print("native caret \(native), \(frames)")
        guard let field = frames["field-baseline"]?.first?.frame,
              let prompt = frames["prompt-baseline"]?.first?.frame,
              abs(field.minY - prompt.minY) <= 0.5 else {
            throw Failure("input and prompt baselines differ")
        }
        if let answer = frames["answer-baseline"]?.first?.frame, abs(field.minY - answer.minY) > 0.5 {
            throw Failure("input and answer baselines differ")
        }
        if typeset {
            guard let caret = frames["caret"]?.first?.frame,
                  let math = frames["math-baseline"]?.first?.frame,
                  let run = frames["input-math"]?.first?.frame,
                  abs(caret.minX - run.maxX) <= 0.5,
                  abs(field.minY - math.minY) <= 0.5,
                  abs(caret.minY - native.minY) <= 0.5, abs(caret.maxY - native.maxY) <= 0.5 else {
                throw Failure("typeset caret or baseline does not match native field")
            }
        } else {
            guard frames["caret"] == nil, let font = editor.font else { throw Failure("expected the native caret") }
            let advance = (editor.string as NSString).size(withAttributes: [.font: font]).width
            guard abs(native.minX - field.minX - advance) <= 0.5 else { throw Failure("native caret has an unexpected gap") }
        }
    }

    private func measureSummon(cold: Bool) async throws {
        let label = cold ? "cold" : "warm"
        let limit = cold ? 150.0 : 50.0
        let originalHost = panel.contentViewController
        defer {
            if cold {
                panel.orderOut(nil)
                panel.makeFirstResponder(nil)
                panel.contentViewController = originalHost
                panel.summon(at: Self.offscreen)
            }
        }
        var samples: [Double] = []
        for _ in 0..<20 {
            panel.orderOut(nil)
            try await Task.sleep(for: .milliseconds(16))
            if cold {
                panel.makeFirstResponder(nil)
                panel.contentViewController = nil
            }
            let start = ProcessInfo.processInfo.systemUptime
            let elapsed = await withCheckedContinuation { continuation in
                CATransaction.begin()
                CATransaction.setCompletionBlock {
                    continuation.resume(returning: (ProcessInfo.processInfo.systemUptime - start) * 1000)
                }
                panel.summon(on: Self.positionDisplay)
                panel.contentView?.layoutSubtreeIfNeeded()
                panel.displayIfNeeded()
                CATransaction.commit()
            }
            guard panel.isVisible, !NSApp.isActive, !panel.isKeyWindow else {
                throw Failure("summon did not keep the offscreen panel visible and non-key")
            }
            samples.append(elapsed)
        }
        samples.sort()
        let median = (samples[9] + samples[10]) / 2
        let p95 = samples[18]
        print(String(format: "%@ summon (n=20): median %.2f ms, p95 %.2f ms", label, median, p95))
        guard median < limit else { throw Failure("\(label) summon median must be under \(Int(limit)) ms") }
    }

    private func changeSetting(_ change: (key: String, value: Any)) async throws {
        switch (change.key, change.value) {
        case ("holdSlots", 0 as Int):
            guard let hold = flintHold else { throw Failure("no held FLINT jobs") }
            hold.release()
            guard await hold.reached(finished: true) else { throw Failure("held FLINT jobs did not finish") }
            for task in seedTasks { _ = await task.value }
            seedTasks.removeAll()
            flintHold = nil
        case ("holdSlots", 1 as Int):
            guard flintHold == nil else { throw Failure("release the current FLINT hold first") }
            let hold = FlintHold(1)
            flintHold = hold
            model.heldFormWork = (.partialFractions, hold)
        case ("holdSlots", 2 as Int):
            guard flintHold == nil else { throw Failure("release the current FLINT hold first") }
            let hold = FlintHold(2)
            flintHold = hold
            seedTasks = hold.seedBothSlots()
            guard await hold.reached() else { throw Failure("two FLINT jobs were not admitted") }
        case ("targetPreviewDelayMs", let delay as Int) where (0...200).contains(delay):
            model.e2eTargetPreviewDelay = .milliseconds(delay)
        case ("degrees", let value as Bool): model.math.degrees = value
        case ("decimalPlaces", let value as Int) where MathOptions.decimalRange.contains(value): model.math.decimalPlaces = value
        case ("caretIsXOR", let value as Bool): model.math.caretIsXOR = value
        case ("implicitMultiplication", let value as Bool): model.math.implicitMultiplication = value
        case ("exactCopy", let value as String) where ExactCopy(rawValue: value) != nil: model.exactCopy = ExactCopy(rawValue: value)!
        case ("codeLanguage", let value as String) where CodeLanguage(rawValue: value) != nil: model.codeLanguage = CodeLanguage(rawValue: value)!
        case ("textSize", let value as Int) where BarTextSize(rawValue: value) != nil: model.textSize = BarTextSize(rawValue: value)!
        case ("barPosition", let value as String) where BarPositionMode(rawValue: value) != nil:
            model.barPositionMode = BarPositionMode(rawValue: value)!
        case ("keepRecent", let value as Bool): model.keepRecent = value
        case ("clearRecent", true as Bool): model.clearRecent()
        default: throw Failure("invalid setting \(change.key)")
        }
    }

    private func snapshotWindow(_ name: String, to url: URL) async throws {
        let defaults = UserDefaults(suiteName: "Sangi.e2e.\(UUID())")!
        let delegate = AppDelegate(defaults: defaults) { _ in false }
        let conflict = OpenShortcut(keyCode: UInt16(kVK_Space), modifiers: NSEvent.ModifierFlags.control.rawValue, character: " ")
        let view: AnyView
        if name.hasPrefix("first-launch") {
            delegate.shortcutWarning = OpenShortcut.standard.registrationWarning
            view = AnyView(FirstLaunchView(delegate: delegate, start: { _ in }))
        } else {
            let paneName = name == "shortcut" ? "General" : name.split(separator: "-").first?.capitalized ?? ""
            guard let pane = SangiSettingsView.Pane(rawValue: paneName) else { throw Failure("unknown window \(name)") }
            if name == "shortcut" { delegate.shortcutWarning = conflict.systemWarning(keeping: delegate.shortcut) }
            // AppKit's off-screen bitmap omits the native tab strip's composited control.
            view = AnyView(SangiSettingsView(model: model, delegate: delegate).paneForm(pane))
        }
        let host = NSHostingController(rootView: view)
        let window = SnapshotWindow(contentViewController: host)
        if name.hasPrefix("first-launch") {
            window.styleMask = [.titled, .fullSizeContentView]
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
        } else {
            window.styleMask = [.titled, .closable]
            window.title = name == "shortcut" ? "General" : name.split(separator: "-").first?.capitalized ?? ""
        }
        window.isReleasedWhenClosed = false
        window.appearance = panel.appearance
        window.alphaValue = 0
        window.setContentSize(host.view.fittingSize)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(175))
        guard !NSApp.isActive, !window.isKeyWindow else { throw Failure("snapshot window took system focus") }
        try snapshot(window.contentView?.superview ?? host.view, to: url)
    }

    // SwiftUI can read backingScaleFactor from its render thread. These overrides only return a constant.
    private final class SnapshotPanel: BarPanel {
        nonisolated override var backingScaleFactor: CGFloat { E2E.snapshotScale }
        override var canBecomeKey: Bool { false }
        private(set) var mouseDeliveries = 0

        override func sendEvent(_ event: NSEvent) {
            switch event.type {
            case .leftMouseDown, .leftMouseDragged, .leftMouseUp: mouseDeliveries += 1
            default: break
            }
            super.sendEvent(event)
        }
    }

    private final class SnapshotWindow: NSWindow {
        nonisolated override var backingScaleFactor: CGFloat { E2E.snapshotScale }
    }

    private func withUndoGroup(if enabled: Bool, _ send: () throws -> Void) rethrows {
        guard enabled, let editor = panel.firstResponder as? NSTextView, let undo = editor.undoManager
        else { return try send() }
        editor.breakUndoCoalescing()
        undo.beginUndoGrouping()
        defer {
            editor.breakUndoCoalescing()
            undo.endUndoGrouping()
        }
        try send()
    }

    @MainActor
    /// A process-local clipboard: never Alan's, and the same with or without a pasteboard service.
    final class Clipboard {
        private(set) var text: String?
        private(set) var image: Data?
        private(set) var data: Data?

        func write(_ text: String, data: Data? = nil) -> Bool {
            self.text = text
            self.data = data
            image = nil
            return true
        }

        func writeImage(_ data: Data) {
            text = nil
            self.data = nil
            image = data
        }

        /// Keep the real editor and target actions within this non-key window.
        func edit(_ key: String, action: Selector, editor: NSTextView) {
            let selection = editor.selectedRange()
            switch key {
            case "c", "x":
                guard selection.length > 0 else { return }
                if write((editor.string as NSString).substring(with: selection)), key == "x" { editor.delete(nil) }
            case "v":
                if let text { editor.insertText(text, replacementRange: selection) }
            case "z", "⇧z":
                // The editor has its own undo manager. The non-key window's manager has no edits.
                let before = editor.string
                if key == "z" { editor.undoManager?.undo() }
                else { editor.undoManager?.redo() }
                if editor.string != before { editor.didChangeText() }
            default:
                _ = editor.tryToPerform(action, with: nil)
            }
        }
    }

    private static let unshifted = "abcdefghijklmnopqrstuvwxyz0123456789 =-[]\\;',./`"
    private static let codes: [Int] = [
        kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H,
        kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P,
        kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
        kVK_ANSI_Y, kVK_ANSI_Z, kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
        kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9, kVK_Space, kVK_ANSI_Equal, kVK_ANSI_Minus,
        kVK_ANSI_LeftBracket, kVK_ANSI_RightBracket, kVK_ANSI_Backslash, kVK_ANSI_Semicolon,
        kVK_ANSI_Quote, kVK_ANSI_Comma, kVK_ANSI_Period, kVK_ANSI_Slash, kVK_ANSI_Grave,
    ]
    private static let shifted = "ABCDEFGHIJKLMNOPQRSTUVWXYZ)!@#$%^&*( +_{}|:\"<>?~"

    private func type(_ string: String) throws {
        for character in string {
            let offset = Self.unshifted.firstIndex(of: character) ?? Self.shifted.firstIndex(of: character)
            let code = offset.map { Self.codes[Self.unshifted.distance(from: Self.unshifted.startIndex, to: $0)] }
            try send(String(character), code: code ?? 0,
                     flags: !Self.unshifted.contains(character) && code != nil ? .shift : [])
        }
    }

    private func press(_ key: String) throws {
        let special: [String: (String, Int, NSEvent.ModifierFlags)] = [
            "esc": ("\u{1B}", kVK_Escape, []), "cmd-?": ("?", kVK_ANSI_Slash, [.command, .shift]), "tab": ("\t", kVK_Tab, []),
            "shift-tab": ("\u{19}", kVK_Tab, .shift), "return": ("\r", kVK_Return, []),
            "delete": ("\u{7F}", kVK_Delete, []), "cmd-delete": ("\u{7F}", kVK_Delete, .command),
            "up": ("\u{F700}", kVK_UpArrow, .numericPad), "down": ("\u{F701}", kVK_DownArrow, .numericPad),
            "page-down": ("\u{F72D}", kVK_PageDown, []), "page-up": ("\u{F72C}", kVK_PageUp, []),
            "left": ("\u{F702}", kVK_LeftArrow, .numericPad), "right": ("\u{F703}", kVK_RightArrow, .numericPad),
            "shift-left": ("\u{F702}", kVK_LeftArrow, [.numericPad, .shift]),
            "cmd-return": ("\r", kVK_Return, .command), "cmd-enter": ("\u{03}", kVK_ANSI_KeypadEnter, .command),
            "cmd-.": (".", kVK_ANSI_Period, .command), "cmd-shift-z": ("Z", kVK_ANSI_Z, [.command, .shift]),
            "caps-cmd-c": ("C", kVK_ANSI_C, [.command, .capsLock]),
        ]
        if let (chars, code, flags) = special[key] {
            try send(chars, code: code, flags: flags)
        } else if key.hasPrefix("cmd-"), key.count == 5, let char = key.last, "cxvaz".contains(char),
                  let index = Self.unshifted.firstIndex(of: char) {
            try send(String(char), code: Self.codes[Self.unshifted.distance(from: Self.unshifted.startIndex, to: index)],
                     flags: .command)
        } else {
            throw Failure("unknown key \(key)")
        }
    }

    private func send(_ characters: String, code: Int, flags: NSEvent.ModifierFlags) throws {
        if panel.isKeyWindow || NSApp.isActive { throw Failure("test panel took keyboard focus (key \(panel.isKeyWindow), active \(NSApp.isActive), keyWindow \(String(describing: NSApp.keyWindow)))") }
        guard panel.isVisible, (panel.firstResponder as? NSTextView)?.isFieldEditor == true else {
            throw Failure("input field editor is unavailable")
        }
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                           context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                           isARepeat: false, keyCode: UInt16(code)) else {
            throw Failure("could not create key event")
        }
        // NSApplication normally asks the window about command equivalents before dispatching the event.
        if !flags.contains(.command) || !panel.performKeyEquivalent(with: event) {
            panel.sendEvent(event)
        }
    }

    private func snapshot(_ view: NSView, to url: URL) throws {
        guard panel.isVisible else { throw Failure("cannot capture a closed panel") }
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        // The window server rounds the bar up to the main display's pixels; clip that rounding off the top.
        let bar = view === panel.contentView ? panel.contentViewController as? NSHostingController<BarView> : nil
        let height = bar.map { min(bounds.height, $0.sizeThatFits(in: bounds.size).height) } ?? bounds.height
        let scale = Self.snapshotScale
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil,
                                     width: Int(ceil(bounds.width * scale)),
                                     height: Int(ceil(height * scale)),
                                     bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure("could not allocate snapshot")
        }
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.translateBy(x: -bounds.minX, y: -bounds.minY)
        // Keep grayscale edges and pixel positions independent of the window backing.
        bitmap.setAllowsFontSmoothing(false)
        bitmap.setShouldSmoothFonts(false)
        bitmap.setAllowsFontSubpixelPositioning(true)
        bitmap.setShouldSubpixelPositionFonts(true)
        bitmap.setAllowsFontSubpixelQuantization(false)
        bitmap.setShouldSubpixelQuantizeFonts(false)
        let context = NSGraphicsContext(cgContext: bitmap, flipped: false)
        view.displayIgnoringOpacity(bounds, in: context)

        guard let image = bitmap.makeImage(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw Failure("could not encode snapshot")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: url)
    }

    private func mismatches(_ expected: [String: Any]) -> [String] {
        let model = self.model, panel = self.panel, clipboard = self.clipboard
        if expected["minBarHeight"] != nil || expected["maxBarHeight"] != nil {
            // Offscreen windows do not necessarily get a display-driven layout pass.
            panel.contentView?.layoutSubtreeIfNeeded()
        }
        let editor = panel.firstResponder as? NSTextView
        // Most assertions don't need an AppKit geometry query. Evaluate only the requested keys.
        let state: [String: () -> Any] = [
            "input": { model.input },
            "answer": { model.answer },
            "answerVisible": { model.shown.showsResult && !model.shown.answer.isEmpty },
            "form": { model.title(for: model.shownForm) },
            "forms": {
                model.forms.map { model.title(for: $0) } + (model.moreForms.isEmpty ? [] : [model.moreTitle + " ▾"])
            },
            "formsAX": {
                guard model.formsAccessible, model.shown.showsResult else { return [] as [[String: Any]] }
                return model.shown.formSegments.map {
                    ["label": $0.label, "selected": $0.selected, "position": "\($0.index) of \($0.count)"] as [String: Any]
                }
            },
            "formAnnouncement": { model.lastFormAnnouncement as Any? ?? NSNull() },
            "formAnnouncementCount": { model.formAnnouncementCount },
            "readingContent": { model.readingContent as Any? ?? NSNull() },
            "moreForms": { model.moreForms.map { model.title(for: $0) } },
            "focusedSurface": { model.focusedSurface.rawValue },
            "selectedIndex": { model.selectedFormIndex as Any? ?? NSNull() },
            "chipTooltip": { model.selectedFormIndex == nil ? NSNull() : model.formTooltip(model.shownForm) as Any },
            "formsLines": {
                let count = model.forms.count + (model.moreForms.isEmpty ? 0 : 1)
                return Self.formTracks.filter { $0.key < count && !$0.value.isEmpty }.count
            },
            "formsScrolls": {
                let count = model.forms.count + (model.moreForms.isEmpty ? 0 : 1)
                let width = BarController.width - Theme.textColumn + Theme.formTrackPull - Theme.barInset
                return Self.formTracks.contains { $0.key < count && $0.value.maxX > width + 0.5 }
            },
            "slotBelow": {
                guard model.slot != nil, !Self.formSlot.isEmpty else { return false }
                let count = model.forms.count + (model.moreForms.isEmpty ? 0 : 1)
                let bottom = Self.formTracks.filter { $0.key < count && !$0.value.isEmpty }.values.map(\.maxY).max() ?? .infinity
                return Self.formSlot.minY >= bottom
            },
            "spoken": { model.spokenAnswer },
            "status": { model.status.map { String($0.text.characters) as Any } ?? NSNull() },
            "pendingForm": { model.pendingForm.map { model.title(for: $0) as Any } ?? NSNull() },
            "statusKind": { model.status?.kind ?? "none" },
            "statusAction": { model.statusAction as Any? ?? NSNull() },
            "factoring": { model.status == .working && model.isFactoring },
            "recent": { model.recent.count },
            "rows": { model.recentRows.map(\.input) },
            "selected": { model.recentSelection as Any? ?? NSNull() },
            "clipboard": { clipboard.text as Any? ?? NSNull() },
            "clipboardImage": { clipboard.image != nil },
            "curves": { model.plot?.count ?? 0 },
            "plotNote": { model.plotNote as Any? ?? NSNull() },
            "scopePreviews": { model.variables.map { BarModel.compactValue($0.answer) ?? $0.answer.text } },
            "caretVisible": {
                guard let editor else { return false }
                let selection = NSRange(location: editor.selectedRange().location, length: 0)
                let caret = editor.firstRect(forCharacterRange: selection, actualRange: nil)
                let local = editor.convert(panel.convertFromScreen(caret), from: nil)
                return editor.visibleRect.insetBy(dx: -2, dy: -2).contains(local.origin)
            },
            "tallBar": { (panel.contentView?.bounds.height ?? 0) > 200 },
            "fitsSmallScreen": {
                let visible = NSRect(x: 0, y: 0, width: 1024, height: 550)
                let position = BarPosition.standard(in: visible, width: panel.frame.width)
                return visible.contains(position.frame(size: panel.frame.size, in: visible))
            },
            "workerChildren": { Int(qalc_factor_worker_children()) },
            "workerReaped": { self.factorWorkerProbe?.reaped == true },
            "canKeepGoing": { model.canKeepGoing },
            "unfactoredDigits": { model.partialDigits as Any? ?? NSNull() },
            "clipboardSHA256": {
                clipboard.text.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() as Any } ?? NSNull()
            },
            "visible": { panel.isVisible },
            "copied": { model.copied },
            "help": { model.helpIsOpen },
            "helpPage": { model.helpPage?.rawValue as Any? ?? NSNull() },
            "helpQuery": { model.isSearchingHelp ? model.helpQuery as Any : NSNull() },
            "helpRows": { model.helpRows.map(\.template) },
            "helpSelection": { model.selectedHelpEntry?.template as Any? ?? NSNull() },
            "helpLibraryAnswer": {
                model.selectedHelpEntry.flatMap { model.helpLibraryExamples[$0.id]?.text } as Any? ?? NSNull()
            },
            "helpExamples": { model.helpExamples.values.filter { $0.tree != nil }.count },
            "helpForms": {
                model.helpIsOpen ? HelpView.forms.map { HelpView.spelling($0.source, caretIsXOR: model.math.caretIsXOR) } : []
            },
            "helpKeys": { model.helpIsOpen ? HelpView.keysFooter as Any : NSNull() },
            "helpScrolled": { panel.helpScrollView.map { $0.documentVisibleRect.minY > 0 } ?? false },
            "textSize": { model.textSize.rawValue },
            "barWidth": { panel.contentView?.bounds.width ?? 0 },
            "unfinished": { model.isUnfinished },
            "note": { model.note as Any? ?? NSNull() },
            "slot": { model.slot as Any? ?? NSNull() },
            "canCopy": { model.canCopy },
            "answerStale": { model.answerStale },
            "clipboardPayload": { clipboard.data != nil },
            "approximate": { model.approximate },
            "digits": { model.answer.count },
            "suggestions": { model.suggestions.map(\.insertion) },
            "suggestionDetails": { model.suggestions.map { row in
                [row.preview?.text, row.description].compactMap { $0 }.joined(separator: " · ")
            } },
            "suggestionUnits": { model.suggestions.compactMap { row in
                if case .unit(let unit, _) = row { return unit.symbol }
                return nil
            } as [String] },
            "suggestion": { model.highlightedSuggestion?.insertion as Any? ?? NSNull() },
            "ghost": { model.ghost },
            "example": { model.exampleAnswer?.text as Any? ?? NSNull() },
            "argument": { model.argumentHint?.label as Any? ?? NSNull() },
            "suggestionAnnouncement": { model.e2eSuggestionAnnouncement as Any? ?? NSNull() },
            "editorText": { editor?.string as Any? ?? NSNull() },
            "selectedText": { editor.map { ($0.string as NSString).substring(with: $0.selectedRange()) } as Any? ?? NSNull() },
            "selectionOffset": { editor?.selectedRange().location as Any? ?? NSNull() },
            "hasMarkedText": { editor?.hasMarkedText() as Any? ?? NSNull() },
            "variables": { model.variables.map { "\($0.name) = \($0.answer.text)" } },
            "logReading": { model.logReading as Any? ?? NSNull() },
            "filler": { model.wordSpans.filter { $0.kind == .filler }.sorted { $0.range.location < $1.range.location }
                .compactMap { Range($0.range, in: model.input).map { String(model.input[$0]) } } },
            "formWords": { model.wordSpans.filter { $0.kind == .formWord }.sorted { $0.range.location < $1.range.location }
                .compactMap { Range($0.range, in: model.input).map { String(model.input[$0]) } } },
            "wave": { model.diagnostic?.range.map { (model.input as NSString).substring(with: $0) } as Any? ?? NSNull() },
            "fix": { model.diagnostic?.fix?.replacement as Any? ?? NSNull() },
        ]
        return expected.keys.sorted().compactMap { key in
            if key == "formAnnouncementStarts", let prefix = expected[key] as? String {
                return model.lastFormAnnouncement?.hasPrefix(prefix) == true
                    ? nil : "form announcement expected prefix \(prefix), got \(model.lastFormAnnouncement ?? "none")"
            }
            if key == "minBarHeight", let minimum = expected[key] as? Double {
                return panel.frame.height >= minimum ? nil : "bar height expected at least \(minimum), got \(panel.frame.height)"
            }
            if key == "maxBarHeight", let maximum = expected[key] as? Double {
                return panel.frame.height <= maximum ? nil : "bar height expected at most \(maximum), got \(panel.frame.height)"
            }
            if key == "spokenContains", let parts = expected[key] as? [String] {
                let spoken = model.spokenAnswer
                return parts.allSatisfy { spoken.contains($0) } ? nil : "spoken expected \(parts), got \(spoken)"
            }
            if ["visibleAnswerGlyphs", "visibleInputGlyphs"].contains(key), let glyphs = expected[key] as? [String] {
                let region = key == "visibleAnswerGlyphs" ? "answer" : "input"
                let visible = Self.glyphRecorder?.frames(in: [region], visibleOnly: true)[region] ?? []
                let missing = glyphs.filter { glyph in !visible.contains { $0.text == glyph } }
                return missing.isEmpty ? nil : "\(region) glyphs clipped or missing: \(missing), visible: \(visible.map(\.text))"
            }
            guard let actual = state[key]?() else { return "unknown expectation \(key)" }
            let wanted = Self.json(expected[key]!)
            let got = Self.json(actual)
            return wanted == got ? nil : "\(key) expected \(wanted), got \(got)"
        }
    }

    private func eventually(timeout: Duration = .seconds(3), _ condition: () -> Bool, otherwise message: () -> String) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Failure(message()) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func json(_ value: Any) -> String {
        let data = try! JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("e2e: \(message)\n".utf8))
        finish(EXIT_FAILURE)
    }

    private static func finish(_ status: Int32) -> Never {
        // Evaluation can outlive the offscreen panel. Leave libqalculate's globals
        // intact until the OS ends this test process and its background threads.
        fflush(nil)
        _exit(status)
    }
}

@MainActor
final class ViewRecorder {
    enum Kind: String { case inserted, removed, animated, enablement, working }
    struct Event {
        let kind: Kind
        let name: String
        let token: UUID
    }

    private(set) var mounted: [String: UUID] = [:]
    private var pending: [Event]?
    func begin() { pending = [] }
    func end() { pending = nil }

    func startedWork() {
        guard pending != nil else { return }
        record(.working, "progress", UUID())
    }

    func record(_ kind: Kind, _ name: String, _ token: UUID) {
        if kind == .inserted { mounted[name] = token }
        if kind == .removed, mounted[name] == token { mounted.removeValue(forKey: name) }
        pending?.append(Event(kind: kind, name: name, token: token))
    }

    func drain() -> [Event] {
        guard let events = pending, !events.isEmpty else { return [] }
        pending = []
        return events
    }
}

extension View {
    @ViewBuilder func e2eFormTrack(_ line: Int) -> some View {
        if E2E.enabled {
            onGeometryChange(for: CGRect.self) { $0.frame(in: .named("form-flow")) } action: {
                E2E.formTracks[line] = $0
            }
        } else { self }
    }

    @ViewBuilder func e2eFormSlot() -> some View {
        if E2E.enabled {
            onGeometryChange(for: CGRect.self) { $0.frame(in: .named("form-flow")) } action: {
                E2E.formSlot = $0
            }
        } else { self }
    }

    @ViewBuilder func e2eView(_ name: String) -> some View {
        if let recorder = E2E.viewRecorder { modifier(ViewProbe(name: name, recorder: recorder)) }
        else { self }
    }
}

private struct ViewProbe: ViewModifier {
    let name: String
    let recorder: ViewRecorder
    @State private var token = UUID()
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        let token = token
        content
            .onAppear { recorder.record(.inserted, name, token) }
            .onDisappear { recorder.record(.removed, name, token) }
            .onChange(of: enabled) { _, _ in
                if name.hasPrefix("row:") { recorder.record(.enablement, name, token) }
            }
            .transaction { @Sendable transaction in
                guard transaction.animation != nil, !transaction.disablesAnimations else { return }
                Task { @MainActor in
                    recorder.record(.animated, name, token)
                }
            }
    }
}

@MainActor
final class GlyphRecorder {
    struct Run: CustomStringConvertible {
        let text: String
        let frame: CGRect

        var description: String { "\(text.debugDescription)@\(frame)" }

        func matches(_ other: Run) -> Bool {
            text == other.text && abs(frame.minX - other.frame.minX) <= 0.25
                && abs(frame.minY - other.frame.minY) <= 0.25 && abs(frame.width - other.frame.width) <= 0.25
                && abs(frame.height - other.frame.height) <= 0.25
        }
    }

    let regions: Set<String>
    fileprivate let markers = NSHashTable<GlyphMarker.View>.weakObjects()

    init(regions: Set<String>) { self.regions = regions }

    func frames(in regions: [String], visibleOnly: Bool = false) -> [String: [Run]] {
        var result: [String: [Run]] = [:]
        for marker in markers.allObjects where regions.contains(marker.region) {
            guard let content = marker.window?.contentView, !marker.isHiddenOrHasHiddenAncestor else { continue }
            if visibleOnly && !marker.visibleRect.insetBy(dx: -0.5, dy: -0.5).contains(marker.bounds) { continue }
            let frame = content.convert(marker.bounds, from: marker)
            result[marker.region, default: []].append(Run(text: marker.text, frame: frame))
        }
        return result.mapValues { $0.sorted {
            ($0.text, $0.frame.minX, $0.frame.minY, $0.frame.width, $0.frame.height)
                < ($1.text, $1.frame.minX, $1.frame.minY, $1.frame.width, $1.frame.height)
        } }
    }
}

extension EnvironmentValues {
    @Entry var e2eRegion: String?
}

extension View {
    @ViewBuilder func e2eGlyphs(_ region: String, active: Bool = true) -> some View {
        if active, E2E.glyphRecorder != nil { environment(\.e2eRegion, region) }
        else { self }
    }

    @ViewBuilder func e2eGlyph(_ text: String, region: String? = nil, active: Bool = true) -> some View {
        if active, let recorder = E2E.glyphRecorder { modifier(GlyphProbe(text: text, region: region, recorder: recorder)) }
        else { self }
    }

    func e2eBaseline(_ name: String, active: Bool = true) -> some View {
        overlay(alignment: Alignment(horizontal: .leading, vertical: .firstTextBaseline)) {
            if active, E2E.glyphRecorder?.regions.contains(name) == true {
                Color.clear.frame(width: 0, height: 0)
                    .alignmentGuide(.firstTextBaseline) { $0[.top] }
                    .e2eGlyph(name, region: name)
            }
        }
    }
}

private struct GlyphProbe: ViewModifier {
    let text: String
    let region: String?
    let recorder: GlyphRecorder
    @Environment(\.e2eRegion) private var containingRegion

    func body(content: Content) -> some View {
        content.background {
            if let region = region ?? containingRegion, recorder.regions.contains(region) {
                GlyphMarker(text: text, region: region, recorder: recorder)
            }
        }
    }
}

// Read the placed AppKit frames at the end of the runloop. SwiftUI can report geometry
// for speculative size proposals that never become a displayed frame.
private struct GlyphMarker: NSViewRepresentable {
    let text: String
    let region: String
    let recorder: GlyphRecorder

    final class View: NSView {
        var text = ""
        var region = ""
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        recorder.markers.add(view)
        return view
    }

    func updateNSView(_ view: View, context: Context) {
        view.text = text
        view.region = region
    }
}
#endif
