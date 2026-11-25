import CQalc
import Foundation

struct Answer: Sendable {
    var text: String
    var approximate: Bool
    var tree: MathNode?
}

/// libqalculate is not thread-safe, so every evaluation runs on one serial queue, off the main thread.
final class Engine: Sendable {
    private let queue = DispatchQueue(label: "sangi.engine", qos: .userInitiated)

    func evaluate(_ expression: String) async -> Answer {
        await withCheckedContinuation { continuation in
            queue.async {
                var approximate: Int32 = 0
                var tree: UnsafeMutablePointer<CChar>?
                guard let text = qalc_eval(expression, &approximate, &tree) else {
                    return continuation.resume(returning: Answer(text: "", approximate: false))
                }
                defer { free(text); free(tree) }
                continuation.resume(returning: Answer(text: String(cString: text), approximate: approximate != 0,
                                                      tree: tree.flatMap { MathNode(json: String(cString: $0)) }))
            }
        }
    }

    func abort() { qalc_abort() }
}
