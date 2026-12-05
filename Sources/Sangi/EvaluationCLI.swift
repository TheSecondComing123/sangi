import Foundation

enum EvaluationCLI {
    static func isOptIn(_ arguments: ArraySlice<String>) -> Bool {
        // Without an opt-in marker, every argument belongs to the legacy math protocol.
        arguments.contains { ["--", "--form", "--json"].contains($0) }
    }

    static func run(_ arguments: ArraySlice<String>) -> Never {
        guard let invocation = Invocation(arguments) else {
            error("usage: Sangi --eval [--] expression [--form form-id] [--json]\n       Sangi --eval --json [--form form-id] -")
            exit(2)
        }
        Task {
            await finish(evaluate(invocation))
        }
        dispatchMain()
    }

    static func finish(_ status: Int32) async -> Never {
        await EngineValue.waitForCleanup()
        exit(status)
    }

    private static func evaluate(_ invocation: Invocation) async -> Int32 {
        let resolver = Resolver()
        guard let input = invocation.expression else {
            return await stream(resolver: resolver, form: invocation.form) ? 0 : 1
        }
        let resolution = await resolver.evaluate(EvaluationInput(input, request: invocation.form))
        if invocation.json {
            await emit(input: input, resolution: resolution)
        } else {
            if let text = resolution.view?.text {
                print(text)
            } else if resolution.status.successful, let info = resolution.status.info {
                print(info.message)
            }
            if !resolution.status.successful {
                error("\(input): \(resolution.status.info?.message ?? "no answer")")
            }
        }
        return resolution.status.successful ? 0 : 1
    }

    private struct Invocation {
        let expression: String?
        var json = false
        var form: FormRequest?

        init?(_ arguments: ArraySlice<String>) {
            var options = arguments
            if options.first == "--" {
                options = options.dropFirst()
                guard let first = options.popFirst() else { return nil }
                expression = first
            } else if let first = options.first, !first.hasPrefix("-") {
                expression = options.popFirst()
            } else {
                guard options.last == "-" else { return nil }
                options = options.dropLast()
                expression = nil
            }
            while let option = options.popFirst() {
                switch option {
                case "--json" where !json:
                    json = true
                case "--form" where form == nil:
                    guard let name = options.popFirst(), let id = FormID(rawValue: name) else { return nil }
                    form = FormRequest(id)
                default: return nil
                }
            }
            if expression == nil && !json { return nil }
        }
    }

    private static func stream(resolver: Resolver, form: FormRequest?) async -> Bool {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var line = Data()
        var oversized = false
        var succeeded = true
        while true {
            // POSIX read delivers a short pipe write while the writer is still open.
            let count = buffer.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                error("Couldn’t read standard input: \(String(cString: strerror(errno)))")
                return false
            }
            var rest = buffer[..<count]
            while !rest.isEmpty {
                let newline = rest.firstIndex(of: 10)
                let part = rest[..<(newline ?? rest.endIndex)]
                if !oversized {
                    // Reserve one extra byte for the CR in CRLF.
                    oversized = line.count + part.count > EvaluationInput.maxBytes + 1
                    if oversized { line.removeAll(keepingCapacity: true) }
                    else { line.append(contentsOf: part) }
                }
                guard let newline else { break }
                if !(await emitLine(line, oversized: oversized, resolver: resolver, form: form)) { succeeded = false }
                line.removeAll(keepingCapacity: true)
                oversized = false
                rest = rest[rest.index(after: newline)...]
            }
        }
        if oversized || !line.isEmpty {
            if !(await emitLine(line, oversized: oversized, resolver: resolver, form: form)) { succeeded = false }
        }
        return succeeded
    }

    private static func emitLine(_ line: Data, oversized: Bool, resolver: Resolver, form: FormRequest?) async -> Bool {
        let bytes = line.last == 13 ? line.dropLast() : line
        if oversized || bytes.count > EvaluationInput.maxBytes {
            await emit(input: nil, resolution: nil, request: form, error: "Input is too large", errorCode: "size-limit")
            return false
        }
        guard let text = String(data: bytes, encoding: .utf8) else {
            await emit(input: nil, resolution: nil, request: form, error: "Input is not valid UTF-8")
            return false
        }
        let resolution = await resolver.evaluate(EvaluationInput(text, request: form))
        await emit(input: text, resolution: resolution)
        return resolution.status.successful
    }

    @MainActor private static func emit(input: String?, resolution: Resolution?, request: FormRequest? = nil,
                                         error: String? = nil, errorCode: String = "invalid-input") {
        var fields = record(input: input, resolution: resolution, request: request, error: error, errorCode: errorCode)
        if let input, let resolution {
            let spans = resolution.inputWordSpans
            let syntax = InputSyntax(input, wordSpans: spans)
            fields["typesetInput"] = syntax.hasFormatting ? syntax.nodes.map(\.latex).joined() : NSNull()
            fields["inputReading"] = spans.compactMap { span -> [String: String]? in
                guard let range = Range(span.range, in: input) else { return nil }
                return ["kind": span.kind.rawValue, "text": String(input[range])]
            }
        }
        var data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(10)
        FileHandle.standardOutput.write(data)
    }

    static func record(input: String?, resolution: Resolution?, request: FormRequest? = nil,
                       error: String? = nil, errorCode: String = "invalid-input") -> [String: Any] {
        func nullable(_ value: Any?) -> Any { value ?? NSNull() }
        let metadata = resolution?.metadata
        let view = resolution?.view
        let answer = if let view, view.estimateNote != nil, !view.text.hasPrefix("≈ ") { "≈ " + view.text } else { view?.text }
        let status = resolution?.status ?? ResultStatus(validity: .invalidInput,
            info: error.map { StatusInfo(code: errorCode, message: $0) })
        var statusFields: [String: Any] = [
            "validity": status.validity.rawValue, "request": status.request.rawValue,
            "coverage": nullable(metadata?.coverage?.kind.rawValue),
            "code": nullable(status.info?.code), "message": nullable(status.info?.message), "action": nullable(status.info?.action),
        ]
        switch metadata?.coverage {
        case .searched(let lower, let upper), .bracketed(let lower, let upper):
            statusFields["range"] = [lower, upper]
        case .conditional(let branches):
            statusFields["branches"] = branches.map { ["text": $0.text, "conditions": conditions($0.conditions)] }
        default: break
        }
        if let errorBound = resolution?.retainedRootErrorBound {
            statusFields["retainedRootErrorBound"] = errorBound
        }
        var record: [String: Any] = [
            "schemaVersion": 1, "input": nullable(input), "kind": (metadata?.kind ?? .other).rawValue,
            "intent": nullable(resolution?.intent.id),
            "requestedForm": nullable((resolution?.requested ?? request)?.form.rawValue),
            "selectedForm": nullable(resolution?.selected?.rawValue),
            "selectedBy": (resolution?.selectedBy ?? .canonical).rawValue,
            "rowForms": (resolution?.rowForms ?? []).map(\.rawValue),
            "namedForms": (resolution?.namedForms ?? []).map(\.rawValue),
            "answer": nullable(answer), "copy": nullable(view?.copyText),
            "slot": nullable(resolution?.slot),
            "retainedFidelity": nullable(status.validity == .valid && status.request == .completed &&
                !["undecidable-comparison", "limit-does-not-exist"].contains(status.info?.code)
                ? metadata?.retainedFidelity.rawValue : nil),
            "displayFidelity": nullable(view?.displayFidelity.rawValue),
            "conditions": conditions((metadata?.conditions ?? []).map { condition in
                var condition = condition
                if let view { condition.vanished = view.visibleConditions.contains { $0.predicate == condition.predicate } }
                return condition
            }),
            "status": statusFields,
        ]
        if let estimatedError = resolution?.estimatedError {
            record["estimatedError"] = estimatedError
        }
        if let measurement = resolution?.measurement {
            record["measurement"] = ["standardUncertainty": measurement.uncertainty,
                                     "source": nullable(measurement.source?.absoluteString),
                                     "version": nullable(measurement.version)]
        }
        return record
    }

    static func conditions(_ values: [Condition]) -> [[String: Any]] {
        values.map { condition in
            var predicate: [String: Any] = ["kind": condition.predicate.kind.rawValue]
            if let name = condition.predicate.symbol { predicate["symbol"] = name }
            if let value = condition.predicate.value { predicate["value"] = value }
            if let expression = condition.predicate.expression { predicate["expression"] = expression }
            return ["text": condition.text, "vanished": condition.vanished, "predicate": predicate]
        }
    }

    private static func error(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
