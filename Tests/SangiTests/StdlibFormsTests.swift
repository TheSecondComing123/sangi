import AppKit
import Synchronization
import Testing
@testable import Sangi

private let triggerExpression = "x/(x^2+5x+6)-2/(x^2+4x+4)"
private let sixChipExpression = "(x^4+5x^3+6x^2)/(x^2-1)"
private let sixChipForms: [FormID] = [.combined, .factored, .partialFractions, .longDivision, .expanded, .latex]

@Test func rationalOffersDeduplicateInSpecOrder() async {
    let resolver = Resolver()
    let trigger = await resolver.evaluate(EvaluationInput(triggerExpression))
    #expect(trigger.rowForms == [.combined, .partialFractions, .expanded, .latex])
    #expect(trigger.namedForms.isEmpty)
    let single = await resolver.evaluate(EvaluationInput("1/(x+1)"))
    #expect(single.rowForms == [.combined, .latex])
    let cancelled = await resolver.evaluate(EvaluationInput("(x^2-1)/(x-1)"))
    #expect(cancelled.rowForms == [.combined, .latex])
    #expect(cancelled.view?.visibleConditions.first?.text == "x ≠ 1")
}

@Test func rationalSixChipFixture() async {
    let resolver = Resolver()
    let initial = await resolver.evaluate(EvaluationInput(sixChipExpression))
    #expect(initial.rowForms == sixChipForms)
    #expect(initial.namedForms.isEmpty)
    let division = await resolver.view(FormRequest(.longDivision), of: initial)
    #expect(division.rowForms == sixChipForms)
    #expect(division.view?.text == "x² + 5x + 7 + (5x + 7) ∕ (x² − 1)")
}

@Test func requestedEquivalentFormRemainsSelected() async {
    let resolver = Resolver()
    let source = "(x^2-1)/(x-1)"
    let base = await resolver.evaluate(EvaluationInput(source))
    let requested = await resolver.evaluate(EvaluationInput(source + " as factored"))
    #expect(requested.selected == .factored && requested.rowForms == [.combined, .factored, .latex])
    #expect(requested.view?.tree == base.view?.tree)
    #expect(requested.view?.copyText == base.view?.copyText)
    let apart = await resolver.evaluate(EvaluationInput("1/(x+1)", request: FormRequest(.partialFractions)))
    #expect(apart.selected == .partialFractions && apart.rowForms == [.combined, .partialFractions, .latex])
}

@Test @MainActor func overflowPreservesSelectedFormWithoutStartingWork() async {
    let calls = Mutex(0)
    let model = BarModel(engine: Engine(observeNative: { _ in calls.withLock { $0 += 1 } }))
    model.input = "255 to base 36"
    await model.waitForEvaluation()
    let before = calls.withLock { $0 }
    #expect(model.forms == AnswerForm.integer)
    #expect(model.moreTitle == "Base 36" && model.selectedFormIndex == 4)
    #expect(model.beginMoreForms() == [.octal, .roman, .base])
    #expect(model.copyText == #"base("73", 36)"# && model.shownForm == .base && model.pendingForm == nil)
    model.dismissMoreForms()
    #expect(calls.withLock { $0 } == before)
    model.select(.roman)
    await model.waitForEvaluation()
    #expect(model.moreTitle == "Roman" && model.copyText == "CCLV")
    #expect(model.cycleForm(by: 1))
    await model.waitForEvaluation()
    #expect(model.shownForm == .exact && model.copyText == "255")
}

@Test func overflowCreationNeverEvaluatesForms() async {
    let calls = Mutex(0)
    let engine = Engine(observeNative: { _ in calls.withLock { $0 += 1 } })
    let answer = await engine.evaluate("(x^20-2)/(x^17+1)", captureValue: true, canonical: true)
    let count = calls.withLock { $0 }
    let offers = Resolver.offers(for: answer, code: nil).selecting(nil)
    #expect(offers.named.contains(.factored) && offers.deferred.contains(.partialFractions))
    #expect(calls.withLock { $0 } == count)
}

@Test func layoutKeepsSelectedFormVisible() {
    let sizes = [130, 115, 193, 160, 121, 82].map { CGSize(width: $0, height: 38) }
    let layout = FormsArrangement(width: 622, sizes: sizes, hint: CGSize(width: 60, height: 24),
                                  slot: CGSize(width: 100, height: 24), slotOnOwnLine: true)
    #expect(layout.tracks.count == 2)
    #expect(layout.chips.map(\.size) == sizes)
    #expect(layout.chips.allSatisfy { $0.minX >= 0 && $0.maxX <= 622 })
    #expect(layout.hint.minX >= layout.chips.last!.maxX)
    #expect(layout.slot.minY > layout.tracks.last!.maxY)
}

@Test @MainActor func backTabDoesNotAcceptSuggestion() async {
    let model = barWithTestEditor()
    model.input = "5 "
    await model.waitForEvaluation()
    #expect(model.moveSuggestion(by: 1))
    #expect(model.highlightedSuggestion != nil)
    let action = BarKeyAction.tab(modifiers: .shift, focus: .input, nativeNavigation: false)
    #expect(action == .cycle(-1))
    if case .cycle(let direction) = action { #expect(model.cycleForm(by: direction)) }
    await model.waitForEvaluation()
    #expect(model.input == "5 " && model.shownForm == .factors)
}

@Test @MainActor func nativeNavigationTakesPrecedenceWhenEnabled() async {
    let model = BarModel()
    model.input = "5 "
    await model.waitForEvaluation()
    #expect(model.moveSuggestion(by: 1))
    #expect(BarKeyAction.tab(modifiers: [], focus: .input, nativeNavigation: true) == .moveFocus(1))
    #expect(BarKeyAction.tab(modifiers: .shift, focus: .input, nativeNavigation: true) == .moveFocus(-1))
    #expect(model.nextKeyboardFocus(from: .input, by: 1) == .forms)
    #expect(model.nextKeyboardFocus(from: .forms, by: 1) == .suggestions)
    #expect(model.nextKeyboardFocus(from: .suggestions, by: 1) == .copy)
    #expect(model.nextKeyboardFocus(from: .copy, by: 1) == .input)
    #expect(BarKeyAction.tab(modifiers: [], focus: .help, nativeNavigation: true) == .swallow)
}

@Test func controlTabLeavesInput() {
    for native in [false, true] {
        #expect(BarKeyAction.tab(modifiers: .control, focus: .input, nativeNavigation: native) == .moveFocus(1))
        #expect(BarKeyAction.tab(modifiers: .control, focus: .forms, nativeNavigation: native) == .pass)
    }
}

@Test func seventhFormOverflowsToMoreWithoutWork() async throws {
    let calls = Mutex(0)
    let resolver = Resolver(engine: Engine(observeNative: { _ in calls.withLock { $0 += 1 } }))
    let base = await resolver.evaluate(EvaluationInput("360"))
    let choices: [AnswerForm] = [.exact, .hex, .binary, .factors, .octal, .roman, .scientific]
    let before = calls.withLock { $0 }
    let offers = FormOffers(row: choices, order: choices).selecting(.scientific)
    #expect(offers.row == Array(choices.prefix(6)) && offers.named == [.scientific])
    #expect(calls.withLock { $0 } == before)
    let view = await resolver.view(FormRequest(.scientific), of: base)
    #expect(view.selected == .scientific && view.view?.text == "3.600E2")
}

@Test @MainActor func dismissedSurfaceRestoresItsInitiator() async {
    let model = BarModel()
    model.input = "49"
    await model.waitForEvaluation()
    for initiator: BarFocus in [.input, .forms, .copy] {
        model.keyboardFocus = initiator
        #expect(!model.beginMoreForms().isEmpty && model.focusedSurface == .menu)
        #expect(BarKeyAction.tab(modifiers: [], focus: model.focusedSurface, nativeNavigation: true) == .pass)
        model.dismissMoreForms()
        #expect(model.focusedSurface == initiator)
        model.helpIsOpen = true
        #expect(model.focusedSurface == .help)
        model.escape { Issue.record("Help must close before the panel") }
        #expect(model.focusedSurface == initiator)
    }
}

@Test func duplicateDisplayKeepsDifferentFidelityOrCopy() async {
    let resolver = Resolver()
    let math = await resolver.evaluate(EvaluationInput("(x^2-1)/(x-1)"))
    let code = await resolver.view(FormRequest(.code), of: math)
    #expect(math.namedForms.contains(.code) && code.selected == .code)
    #expect(code.view?.text == math.view?.text)
    #expect(code.view?.copyText == "x + 1" && math.view?.copyText == "x + 1  (x ≠ 1)")
}

@Test @MainActor func quickBackTabCancelsRequestedForm() async {
    let model = BarModel()
    model.input = "255"
    await model.waitForEvaluation()
    #expect(model.cycleForm(by: 1))
    #expect(model.cycleForm(by: -1))
    await model.waitForEvaluation()
    #expect(model.shownForm == .exact && model.copyText == "255")
}
