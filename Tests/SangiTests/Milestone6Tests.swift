import AppKit
import Carbon
import SwiftUI
import Testing
@testable import Sangi

@Test @MainActor func mathSettingsReevaluateCurrentInput() async {
    let model = BarModel()
    model.input = "sin 30"
    await model.waitForEvaluation()
    #expect(model.approximate && model.status == .warning(AttributedString("In radians")))
    model.math.degrees = true
    await model.waitForEvaluation()
    #expect(model.answer == "1 ∕ 2" && !model.approximate && model.status == nil)
    #expect(model.diagnostic == nil)
    model.math.degrees = false
    await model.waitForEvaluation()
    #expect(model.approximate && model.status == .warning(AttributedString("In radians")))
    model.input = "sin(30°)"
    await model.waitForEvaluation()
    #expect(model.answer == "1 ∕ 2")

    model.input = "5^3"
    await model.waitForEvaluation()
    #expect(model.answer == "125")
    model.math.caretIsXOR = true
    await model.waitForEvaluation()
    #expect(model.answer == "6")
    model.input = "5**3"
    await model.waitForEvaluation()
    #expect(model.answer == "125")

    model.input = "2(3 + 4)"
    await model.waitForEvaluation()
    #expect(model.answer == "14")
    model.math.implicitMultiplication = false
    await model.waitForEvaluation()
    #expect(model.status == .error(AttributedString("Use * for multiplication")))
    model.input = "2*(3 + 4)"
    await model.waitForEvaluation()
    #expect(model.answer == "14" && model.status == nil)
    model.input = "2x"
    await model.waitForEvaluation()
    #expect(model.status == .error(AttributedString("Use * for multiplication")))
    model.input = "5 km/h to m/s"
    await model.waitForEvaluation()
    #expect(model.status == nil && !model.answer.isEmpty)
}

@Test @MainActor func decimalPlacesChangeOnlyDecimalOutput() async {
    let model = BarModel()
    model.input = "sqrt(2)"
    await model.waitForEvaluation()
    let exact = model.answer
    model.math.decimalPlaces = 3
    await model.waitForEvaluation()
    #expect(model.answer == exact && !model.approximate)
    model.select(.decimal)
    await model.waitForEvaluation()
    #expect(model.answer == "1.414" && model.approximate)
    model.math.decimalPlaces = 12
    await model.waitForEvaluation()
    #expect(model.answer == "1.414213562373")
    model.input = "10/21 to decimal"
    await model.waitForEvaluation()
    #expect(model.copyText == "0.(476190)")
    model.math.decimalPlaces = 3
    await model.waitForEvaluation()
    #expect(model.copyText == "0.476")
}

@Test @MainActor func copySettingsUpdateCurrentAnswer() async {
    let model = BarModel()
    model.input = "sqrt(8) + 1/3"
    await model.waitForEvaluation()
    #expect(model.copyText == "2*sqrt(2) + 1/3")
    model.exactCopy = .unicode
    #expect(model.copyText == "2√2 + ⅓")
    model.select(.code)
    await model.waitForEvaluation()
    #expect(model.copyText == #"2*math.sqrt(2) + __import__("fractions").Fraction(1, 3)"#)
    model.input = "sqrt(8)"
    await model.waitForEvaluation()
    #expect(model.shownForm == .exact)
    model.select(.code)
    await model.waitForEvaluation()
    model.codeLanguage = .cpp
    await model.waitForEvaluation()
    #expect(model.copyText == "2.0*std::sqrt(2.0)" && model.note == "in C++")
    model.codeLanguage = .swift
    await model.waitForEvaluation()
    #expect(model.copyText == "2.0*Foundation.sqrt(2.0)" && model.note == "in Swift")
    model.input = "sqrt(8) as python"
    await model.waitForEvaluation()
    #expect(model.copyText == "2*math.sqrt(2)" && model.note == "in Python")
}

@Test @MainActor func preferencesPersistAndTextScaleUsesBoardValues() throws {
    let name = "Sangi.test.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let model = BarModel(defaults: defaults)
    #expect(model.textSize == .standard)
    #expect(BarTextSize.allCases.map(\.scale) == [1.0, 1.25, 1.5, 2.0])
    model.textSize = .largest
    model.math.degrees = true
    model.math.decimalPlaces = 5
    model.math.caretIsXOR = true
    model.math.implicitMultiplication = false
    model.exactCopy = .unicode
    model.codeLanguage = .swift
    model.barPositionMode = .centre

    let reopened = BarModel(defaults: defaults)
    #expect(reopened.math == model.math)
    #expect(reopened.exactCopy == .unicode && reopened.codeLanguage == .swift)
    #expect(reopened.textSize == .largest)
    #expect(reopened.barPositionMode == .centre)

    let app = AppDelegate(defaults: defaults) { _ in false }
    #expect(app.shouldShowWelcome && app.showInMenuBar)
    app.showInMenuBar = false
    #expect(!AppDelegate(defaults: defaults, updateLogin: { _ in false }).showInMenuBar)
    #expect(app.finishWelcome(launchAtLogin: false))
    #expect(!AppDelegate(defaults: defaults, updateLogin: { _ in false }).shouldShowWelcome)

    let shortcut = OpenShortcut(keyCode: UInt16(kVK_Space), modifiers: NSEvent.ModifierFlags.control.rawValue, character: " ")
    defaults.set(try JSONEncoder().encode(shortcut), forKey: "openShortcut")
    #expect(AppDelegate(defaults: defaults, updateLogin: { _ in false }).shortcut == shortcut)
}

@Test @MainActor func statusMenuKeepsItsActionsWithAMenuBarShortcut() {
    let app = AppDelegate(defaults: .standard) { _ in false }
    let items = app.statusMenu().items.filter { !$0.isSeparatorItem }
    #expect(items.map(\.title) == ["Open Sangi", "Reset Bar Position", "Sangi Help", "Settings…", "About Sangi", "Quit Sangi"])
    #expect(items.map(\.keyEquivalent) == [app.shortcut.character, "", "?", ",", "", "q"])
    #expect(items[0].keyEquivalentModifierMask == app.shortcut.flags)
}

@Test func shortcutConflictRequiresEnabledMatchingKeyAndModifiers() {
    let shortcut = OpenShortcut(keyCode: UInt16(kVK_Space), modifiers: NSEvent.ModifierFlags.control.rawValue, character: " ")
    func preference(enabled: Bool, key: Int, flags: NSEvent.ModifierFlags) -> [String: Any] {
        ["60": ["enabled": enabled, "value": ["parameters": [65535, key, Int(flags.rawValue)]]]]
    }
    #expect(shortcut.conflicts(with: preference(enabled: true, key: kVK_Space, flags: .control)))
    #expect(!shortcut.conflicts(with: preference(enabled: false, key: kVK_Space, flags: .control)))
    #expect(!shortcut.conflicts(with: preference(enabled: true, key: kVK_Space, flags: .option)))
    #expect(!shortcut.conflicts(with: preference(enabled: true, key: kVK_ANSI_A, flags: .control)))
    #expect(shortcut.systemWarning(keeping: .standard) == "macOS uses ⌃ Space. Press another, or esc to keep ⌥ Space.")
    #expect(OpenShortcut.standard.registrationWarning == "Another app uses ⌥ Space. Press another shortcut.")
}

@Test @MainActor func loginUpdatesUseOnlyInjectedService() {
    let name = "Sangi.login.test.\(UUID())"
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    var requests: [Bool] = []
    var fail = true
    let app = AppDelegate(defaults: defaults) { enabled in
        requests.append(enabled)
        if fail { throw CocoaError(.featureUnsupported) }
        return enabled
    }
    #expect(app.shouldShowWelcome && requests.isEmpty)
    #expect(!app.finishWelcome(launchAtLogin: true))
    #expect(app.shouldShowWelcome && !app.loginEnabled && app.loginError?.isEmpty == false)
    fail = false
    #expect(app.finishWelcome(launchAtLogin: true))
    #expect(!app.shouldShowWelcome && app.loginEnabled && app.loginError == nil)
    #expect(app.finishWelcome(launchAtLogin: true))
    app.setLogin(false)
    #expect(!app.loginEnabled && requests == [true, true, false])

    defaults.removePersistentDomain(forName: name)
    let declinesLogin = AppDelegate(defaults: defaults) { enabled in
        requests.append(enabled)
        return enabled
    }
    #expect(declinesLogin.finishWelcome(launchAtLogin: false))
    #expect(requests == [true, true, false])
}

@Test func shortcutRecorderRequiresOptionOrControlAndNamesSpecialKeys() throws {
    func record(_ key: Int, _ character: String, _ flags: NSEvent.ModifierFlags) throws -> OpenShortcut? {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                                timestamp: 0, windowNumber: 0, context: nil,
                                                characters: character, charactersIgnoringModifiers: character,
                                                isARepeat: false, keyCode: UInt16(key)))
        return OpenShortcut(event: event)
    }
    #expect(try record(kVK_ANSI_A, "a", []) == nil)
    #expect(try record(kVK_ANSI_A, "A", .shift) == nil)
    #expect(try record(kVK_ANSI_C, "c", .command) == nil)
    #expect(try record(kVK_ANSI_V, "V", [.command, .shift]) == nil)
    #expect(try record(kVK_F5, "\u{F708}", []) == nil)
    #expect(try record(kVK_F5, "\u{F708}", .option)?.label == "⌥ F5")
    for (key, label) in [
        (kVK_Escape, "Esc"), (kVK_Home, "Home"), (kVK_End, "End"), (kVK_PageUp, "Page Up"),
        (kVK_PageDown, "Page Down"), (kVK_ForwardDelete, "Forward Delete"), (kVK_ANSI_KeypadEnter, "Keypad Enter"),
    ] {
        #expect(try record(key, "", .option)?.label == "⌥ " + label)
    }
}

@Test(arguments: ["d/dt t^2", "d/da a^2", "d/dx(x^2)", "d/dλ λ^2"])
func derivativeUsesTheRequestedLetter(_ source: String) async {
    let answer = await Engine().evaluate(source)
    let variable = String(source.dropFirst(3).prefix(1))
    #expect(answer.text == "2" + variable)
    #expect(answer.tree == .multiply([.number("2"), .variable(variable)]))
}

@Test @MainActor func bareDerivativeIsUnfinished() async {
    let model = BarModel()
    model.input = "d/dx"
    await model.waitForEvaluation()
    #expect(model.isUnfinished && model.answer.isEmpty && model.status == nil)
}

@Test @MainActor func helpExamplesMatchTheDisplayedMath() async {
    let model = BarModel()
    await model.loadHelpExamples()
    for source in HelpView.actions {
        let node = model.helpExamples[source]?.tree
        model.input = source
        await model.waitForEvaluation()
        #expect(node != nil && model.tree == node, "\(source) displayed \(model.answer)")
    }
    if case .plot(let curves) = model.helpExamples["plot sin x"]?.tree {
        #expect(curves.count == 1 && curves[0].segments[0].count > 2)
    } else { Issue.record("Help's plot has no engine samples") }
}

@Test @MainActor func invalidCaretXOROffersPowerFix() async {
    let model = barWithTestEditor()
    model.math.caretIsXOR = true
    for source in ["5 m^2 to cm^2", "x^2 = 4", "e^2", "0*(1.5^3)"] {
        model.input = source
        await model.waitForEvaluation()
        #expect(model.status == .error(AttributedString("XOR needs whole numbers")), Comment(rawValue: source))
        #expect(model.diagnostic?.fix?.example == "**")
        #expect(model.applyFix())
        await model.waitForEvaluation()
        if source == "5 m^2 to cm^2" {
            #expect(model.input == "5 m**2 to cm^2")
            #expect(model.applyFix())
            await model.waitForEvaluation()
        }
        #expect(model.input == source.replacingOccurrences(of: "^", with: "**"))
        #expect(model.status == nil)
    }
}

@Test(arguments: ["1 kWh to J", "5 Nm", "3 mAh to C", "4 EUR", "[1 2 3]", "[1 2; 3 4]"])
func explicitMultiplicationKeepsUnitsAndMatrixSeparators(_ source: String) async {
    var options = MathOptions()
    options.implicitMultiplication = false
    let engine = Engine()
    let actual = await engine.evaluate(source, math: options)
    let usual = await engine.evaluate(source)
    #expect(!actual.isError && !actual.text.isEmpty && actual.text == usual.text, Comment(rawValue: actual.message ?? actual.text))
}

@Test(arguments: ["4 USD", "100 kmh"])
func explicitMultiplicationKeepsNativeUnitReading(_ source: String) async {
    var options = MathOptions()
    options.implicitMultiplication = false
    let engine = Engine()
    let ordinary = await engine.evaluate(source)
    let explicit = await engine.evaluate(source, math: options)
    #expect(explicit.text == ordinary.text && explicit.message == ordinary.message)
}

@Test @MainActor func explicitMultiplicationKeepsMatrixAssignmentAndRejectsVariables() async {
    let model = BarModel()
    model.math.implicitMultiplication = false
    model.input = "x = [1 2 3]"
    await model.waitForEvaluation()
    #expect(model.status == nil && model.tree != nil)
    model.input = "x y"
    await model.waitForEvaluation()
    #expect(model.status == .error(AttributedString("Use * for multiplication")))
}

@Test func decimalUsesTenPlacesByDefault() async {
    #expect(MathOptions().decimalPlaces == 10)
    #expect(await Engine().evaluate("pi", form: .decimal).text == "3.1415926536")
}

@Test(arguments: [
    ("10^-15", 10, "1E−15"),
    ("sqrt(2)/10^12", 10, "1.414213562E−12"),
    ("sqrt(2)/10^12", 3, "1.41E−12"),
    ("sqrt(2)/10^12", 0, "1E−12"),
    ("-1/3", 0, "−3E−1"),
])
func decimalPlacesKeepNonzeroValues(_ source: String, _ places: Int, _ expected: String) async {
    var options = MathOptions()
    options.decimalPlaces = places
    let answer = await Engine().evaluate(source, form: .decimal, math: options)
    #expect(!answer.isError && answer.text == expected)
}

@Test @MainActor func plainCopyKeepsQuantityNotationAndNormalizesInfinity() async {
    let model = BarModel()
    for (source, plain, unicode) in [
        ("30deg", "30°", "30°"), ("3 kg", "3 kg", "3 kg"), ("infinity", "inf", "+∞"),
        ("-1/3", "-1/3", "−⅓"), ("5 km/h to m/s as exact", "25/18 m/s", "25⁄18 m/s"),
    ] {
        model.exactCopy = .plain
        model.input = source
        await model.waitForEvaluation()
        #expect(model.copyText == plain, Comment(rawValue: source))
        model.exactCopy = .unicode
        #expect(model.copyText == unicode, Comment(rawValue: source))
    }
}

@Test @MainActor func settingsFormatSolutionsMatricesAndIntegralNotes() async {
    let model = BarModel()
    model.input = "x^2 = 4"
    await model.waitForEvaluation()
    #expect(model.copyText == "x = -2, 2")
    model.exactCopy = .unicode
    #expect(model.copyText == "x = −2, 2")
    #expect(!model.forms.contains(.code))
    model.codeLanguage = .swift

    model.input = "[1 2; 3 4]"
    await model.waitForEvaluation()
    model.select(.code)
    await model.waitForEvaluation()
    #expect(model.copyText == "[[1.0, 2.0], [3.0, 4.0]]")

    model.input = "cos x = x to decimal"
    await model.waitForEvaluation()
    model.math.decimalPlaces = 4
    await model.waitForEvaluation()
    #expect(model.shownForm == .decimal && model.answer == "x ≈ 0.7391" && model.note == "1 candidate in −20…20")

    model.input = "∫ 0..1 e^(-x^2) as decimal"
    await model.waitForEvaluation()
    #expect(model.shownForm == .decimal && model.answer == "0.7468" && model.note == nil && model.approximate)
}

@Test func plottedTrigUsesTheSelectedAngleUnit() async {
    var degrees = MathOptions()
    degrees.degrees = true
    let answer = await Engine().evaluate("plot sin x", math: degrees)
    guard case .plot(let curves) = answer.tree,
          let point = curves.first?.segments.last?.last else {
        Issue.record("Missing sampled curve")
        return
    }
    #expect(point.x == 10 && abs(point.y - sin(10 * Double.pi / 180)) < 0.000001)
}
