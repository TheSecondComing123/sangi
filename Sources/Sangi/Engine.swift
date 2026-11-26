import CQalc
import Foundation

struct Answer: Sendable {
    var text: String
    var approximate = false
    var isInteger = false
    var isError = false
    var stopped = false       // aborted: by ⌘., by a newer edit, or after 30 s
    var message: String?      // libqalculate's first error, else its first warning
    var tree: MathNode?
    var typed: AnswerForm?    // a form asked for in the input: 255 to hex
    var decimalDigitCount = 0
}

/// libqalculate is not thread-safe, so every evaluation runs on one serial queue, off the main thread.
final class Engine: Sendable {
    private static let queue = DispatchQueue(label: "sangi.engine", qos: .userInitiated)   // one for every Engine: they share one Calculator

    /// Evaluates exactly, then shows the result in `form` (exact, decimal, hex, binary or factors).
    func evaluate(_ expression: String, form: AnswerForm = .exact, unitPreview: Bool = false) async -> Answer {
        guard !Task.isCancelled else { return Answer(text: "", stopped: true) }
        let request = Request()
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.queue.async {
                    var flags: Int32 = 0
                    var digits: Int32 = 0
                    var tree: UnsafeMutablePointer<CChar>?
                    var message: UnsafeMutablePointer<CChar>?
                    let reading = Reading(expression, isFunction: { qalc_is_function($0) != 0 })
                    let options = form.rawValue | (reading.factor ? 16 : 0) | (reading.expand ? 32 : 0) | (unitPreview ? 64 : 0)
                    let text = qalc_eval(request.handle, reading.expression, Int32(options), &flags, &digits, &tree, &message)
                    defer { free(text); free(tree); free(message) }
                    continuation.resume(returning: Answer(text: text.map { String(cString: $0) } ?? "",
                                                          approximate: flags & 1 != 0, isInteger: flags & 2 != 0,
                                                          isError: flags & 4 != 0, stopped: flags & 8 != 0,
                                                          message: message.map { String(cString: $0) },
                                                          tree: tree.flatMap { MathNode(json: String(cString: $0)) },
                                                          typed: reading.form, decimalDigitCount: Int(digits)))
                }
            }
        } onCancel: {
            qalc_cancel(request.handle)
        }
        return Task.isCancelled ? Answer(text: "", stopped: true) : answer
    }

    /// Native request creation and destruction are independent of the calculator, and cancellation is synchronized in CQalc.
    private final class Request: @unchecked Sendable {
        let handle = qalc_request_create()!
        deinit { qalc_request_destroy(handle) }
    }
}
