import CQalc
import Foundation

struct Answer: Sendable {
    var text: String
    var approximate = false
    var isInteger = false
    var tree: MathNode?
}

/// libqalculate is not thread-safe, so every evaluation runs on one serial queue, off the main thread.
final class Engine: Sendable {
    private let queue = DispatchQueue(label: "sangi.engine", qos: .userInitiated)

    /// Evaluates exactly, then shows the result in `form` (exact, decimal, hex, binary or factors).
    func evaluate(_ expression: String, form: AnswerForm = .exact) async -> Answer {
        await withCheckedContinuation { continuation in
            queue.async {
                var flags: Int32 = 0
                var tree: UnsafeMutablePointer<CChar>?
                guard let text = qalc_eval(expression, Int32(form.rawValue), &flags, &tree) else {
                    return continuation.resume(returning: Answer(text: ""))
                }
                defer { free(text); free(tree) }
                continuation.resume(returning: Answer(text: String(cString: text), approximate: flags & 1 != 0, isInteger: flags & 2 != 0,
                                                      tree: tree.flatMap { MathNode(json: String(cString: $0)) }))
            }
        }
    }

    func abort() { qalc_abort() }
}
