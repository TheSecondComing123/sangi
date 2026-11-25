import AppKit
import Observation

@MainActor
@Observable
final class BarModel {
    var input = ""
    private(set) var answer = ""        // what ⌘C copies, in the form shown
    private(set) var approximate = false
    private(set) var tree: MathNode?    // nil for LaTeX and Code, which are shown as source
    private(set) var form = AnswerForm.exact
    private(set) var copied = false

    private var exact: Answer?
    private let engine = Engine()
    private var evaluation: Task<Void, Never>?

    /// The forms on offer, in one fixed order per kind; none until there is an answer.
    var forms: [AnswerForm] {
        guard let exact else { return [] }
        return exact.isInteger ? AnswerForm.integer : AnswerForm.result
    }

    /// The chosen form if this answer has it, otherwise Exact.
    var shownForm: AnswerForm { forms.contains(form) ? form : .exact }

    /// The one quiet fact on the right of the forms line.
    var note: String? {
        switch shownForm {
        case .code: "in Python"
        case .factors: tree.flatMap(Self.divisors).map { $0 == 2 ? "prime" : MathView.grouped("\($0)") + " divisors" }
        default: nil
        }
    }

    func warmUp() {
        Task { _ = await engine.evaluate("0") }   // loads libqalculate's definitions before the first keystroke
    }

    /// Re-evaluates on every edit; a newer edit cancels the one still running.
    func evaluate() {
        evaluation?.cancel()
        engine.abort()
        let expression = input
        guard !expression.trimmingCharacters(in: .whitespaces).isEmpty else {
            exact = nil
            answer = ""
            tree = nil
            form = .exact
            return
        }
        evaluation = Task {
            let exact = await engine.evaluate(expression)
            guard !Task.isCancelled else { return }
            self.exact = exact.text.isEmpty ? nil : exact
            var shown = exact
            switch shownForm {
            case .exact: break
            case .latex: shown = Answer(text: exact.tree?.latex ?? exact.text, approximate: exact.approximate)
            case .code: shown = Answer(text: exact.tree?.python ?? exact.text, approximate: exact.approximate)
            case let other:
                shown = await engine.evaluate(expression, form: other)
                guard !Task.isCancelled else { return }
            }
            answer = shown.text
            approximate = shown.approximate
            tree = shown.tree
        }
    }

    /// ⇥ and ⇧⇥ step through the forms, wrapping around.
    func cycleForm(by step: Int) -> Bool {
        guard let i = forms.firstIndex(of: shownForm) else { return false }
        select(forms[(i + step + forms.count) % forms.count])
        return true
    }

    func select(_ form: AnswerForm) {
        self.form = form
        evaluate()
    }

    /// Esc steps down: clear the input, then close.
    func escape(close: () -> Void) {
        if input.isEmpty { close() } else { input = "" }
    }

    @discardableResult
    func copyAnswer() -> Bool {
        guard !answer.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.copyable(answer), forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            copied = false
        }
        return true
    }

    /// A repeating decimal copies as 0.(476190); the overline mark has no plain-text form.
    private static func copyable(_ text: String) -> String {
        guard let bar = text.firstIndex(of: "¯") else { return text }
        return text[..<bar] + "(" + text[text.index(after: bar)...] + ")"
    }

    /// Divisor count from a prime factorisation: the product of each exponent plus one.
    private static func divisors(_ node: MathNode) -> Int? {
        let factors: [MathNode]
        if case .multiply(let all) = node { factors = all } else { factors = [node] }
        var count = 1
        for factor in factors {
            switch factor {
            case .number(let p) where !p.hasPrefix("−") && p != "0" && p != "1": count *= 2
            case .power(.number, .number(let e)): guard let e = Int(e) else { return nil }; count *= e + 1
            default: return nil
            }
        }
        return count
    }
}
