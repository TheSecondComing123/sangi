import AppKit
import Observation

@MainActor
@Observable
final class BarModel {
    var input = ""
    private(set) var answer = ""
    private(set) var approximate = false
    private(set) var tree: MathNode?
    private(set) var copied = false

    private let engine = Engine()
    private var evaluation: Task<Void, Never>?

    func warmUp() {
        Task { _ = await engine.evaluate("0") }   // loads libqalculate's definitions before the first keystroke
    }

    /// Re-evaluates on every edit; a newer edit cancels the one still running.
    func evaluate() {
        evaluation?.cancel()
        engine.abort()
        let expression = input
        guard !expression.trimmingCharacters(in: .whitespaces).isEmpty else {
            answer = ""
            tree = nil
            return
        }
        evaluation = Task {
            let result = await engine.evaluate(expression)
            guard !Task.isCancelled else { return }
            answer = result.text
            approximate = result.approximate
            tree = result.tree
        }
    }

    /// Esc steps down: clear the input, then close.
    func escape(close: () -> Void) {
        if input.isEmpty { close() } else { input = "" }
    }

    @discardableResult
    func copyAnswer() -> Bool {
        guard !answer.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(answer, forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            copied = false
        }
        return true
    }
}
