import CQalc
import Foundation

struct Answer: Sendable {
    var text: String
    var approximate: Bool
}

/// libqalculate is not thread-safe, so every evaluation runs on one serial queue, off the main thread.
final class Engine: Sendable {
    private let queue = DispatchQueue(label: "sangi.engine", qos: .userInitiated)

    func evaluate(_ expression: String) async -> Answer {
        await withCheckedContinuation { continuation in
            queue.async {
                var approximate: Int32 = 0
                guard let text = qalc_eval(expression, &approximate) else {
                    return continuation.resume(returning: Answer(text: "", approximate: false))
                }
                defer { free(text) }
                continuation.resume(returning: Answer(text: String(cString: text), approximate: approximate != 0))
            }
        }
    }

    func abort() { qalc_abort() }
}
