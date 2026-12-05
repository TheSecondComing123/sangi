import Foundation
import Synchronization
import Testing
@testable import Sangi

private let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

private struct Contract {
    let id: String
    let input: EvaluationInput
    let expected: [String: Any]
    let cliExit: Int32
    let swiftOnly: Bool
    let timezones: [String]
    let clock: Date?

    init(_ row: [String: Any]) throws {
        id = try #require(row["id"] as? String)
        let source = try #require(row["source"] as? String)
        let request = try #require(row["request"] as? [String: Any])
        var form: FormRequest?
        if let name = request["form"] as? String {
            form = FormRequest(try #require(FormID(rawValue: name)))
        }
        var math = MathOptions()
        math.degrees = request["degrees"] as? Bool ?? math.degrees
        math.decimalPlaces = request["places"] as? Int ?? math.decimalPlaces
        let copy: ExactCopy = if let name = request["copyStyle"] as? String {
            try #require(["plain": .plain, "unicode": .unicode][name] ?? ExactCopy(rawValue: name))
        } else { .plain }
        input = EvaluationInput(source, request: form, math: math, copyStyle: copy)
        expected = try #require(row["expected"] as? [String: Any])
        cliExit = Int32(try #require(row["cliExit"] as? Int))
        swiftOnly = row["swiftOnly"] as? Bool ?? false
        timezones = row["timezones"] as? [String] ?? []
        if let iso = request["clock"] as? String {
            let day = try #require(CivilDate(iso: iso[...]))
            clock = Date(timeIntervalSince1970: Double(day.day) * 86_400)
            #expect(swiftOnly, Comment(rawValue: id))
        } else {
            clock = nil
        }
        if math != MathOptions() || copy != .plain { #expect(swiftOnly, Comment(rawValue: id)) }
        if expected["answer"] is String, cliExit == 0 {
            for key in ["kind", "selectedForm", "rowForms", "answer", "copy", "retainedFidelity", "displayFidelity", "conditions", "status"] {
                #expect(expected[key] != nil, "\(id) needs \(key)")
            }
        }
    }

    func check(_ actual: [String: Any]) throws {
        try Self.check(expected, against: actual, at: id)
    }

    private static func check(_ expected: [String: Any], against actual: [String: Any], at path: String) throws {
        for (key, value) in expected {
            let field = path + "." + key
            let got = try #require(actual[key], "\(field) is missing")
            if let members = value as? [String: Any] {
                try check(members, against: #require(got as? [String: Any], Comment(rawValue: field)), at: field)
            } else {
                let options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .sortedKeys]
                let observed = try JSONSerialization.data(withJSONObject: got, options: options)
                let wanted = try JSONSerialization.data(withJSONObject: value, options: options)
                #expect(observed == wanted, "\(field): expected \(value), got \(got)")
            }
        }
    }
}

private func contracts() throws -> [Contract] {
    let directory = tests.appending(path: "Contracts")
    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    try #require(!files.isEmpty)
    return try files.flatMap { file in
        let rows = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        return try rows.map(Contract.init)
    }
}

@Test func allShippedRegistryWordsHaveContractRows() throws {
    let covered = Set(try contracts().compactMap { row -> FormID? in
        guard row.cliExit == 0, row.expected["copy"] is String,
              let selected = row.expected["selectedForm"] as? String else { return nil }
        return FormID(rawValue: selected)
    })
    for word in Words.forms where word.shipped {
        #expect(covered.contains(word.id), "No successful contract selects \(word.canonical)")
    }
}

private struct CLIResult {
    let exit: Int32
    let output: String
    let error: String

    func records() throws -> [[String: Any]] {
        try output.split(separator: "\n").map { line in
            let json = try JSONSerialization.jsonObject(with: Data(line.utf8))
            let record = try #require(json as? [String: Any])
            #expect(record["schemaVersion"] as? Int == 1)
            return record
        }
    }

    func record() throws -> [String: Any] {
        let rows = try records()
        try #require(rows.count == 1)
        return rows[0]
    }
}

private func cli(_ arguments: [String], stdin: Data = Data(), timezone: String? = nil) throws -> CLIResult {
    let scratch = FileManager.default.temporaryDirectory.appending(path: "sangi-cli-\(UUID())")
    let files = FileManager.default
    try files.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: scratch) }
    let inputURL = scratch.appending(path: "stdin")
    let outputURL = scratch.appending(path: "stdout")
    let errorURL = scratch.appending(path: "stderr")
    try stdin.write(to: inputURL)
    try Data().write(to: outputURL)
    try Data().write(to: errorURL)
    let input = try FileHandle(forReadingFrom: inputURL)
    let output = try FileHandle(forWritingTo: outputURL)
    let error = try FileHandle(forWritingTo: errorURL)
    defer { try? input.close(); try? output.close(); try? error.close() }

    // Files keep large input and output from filling a subprocess pipe before waitUntilExit.
    let process = Process()
    process.executableURL = tests.deletingLastPathComponent().appending(path: ".build/debug/Sangi")
    process.arguments = ["--eval"] + arguments
    if let timezone { process.environment = ProcessInfo.processInfo.environment.merging(["TZ": timezone]) { _, tz in tz } }
    process.standardInput = input
    process.standardOutput = output
    process.standardError = error
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationReason == .exit)
    return CLIResult(exit: process.terminationStatus,
                     output: try String(contentsOf: outputURL, encoding: .utf8),
                     error: try String(contentsOf: errorURL, encoding: .utf8))
}

@Test func stdlibResolverContract() async throws {
    let resolver = Resolver()
    for row in try contracts() {
        let evaluator = row.clock.map { date in Resolver(engine: Engine(clock: { date })) } ?? resolver
        let result = await evaluator.evaluate(row.input)
        var actual = EvaluationCLI.record(input: row.input.source, resolution: result)
        actual["visibleConditions"] = EvaluationCLI.conditions(result.view?.visibleConditions ?? [])
        try row.check(actual)
        #expect(result.status.successful == (row.cliExit == 0), Comment(rawValue: row.id))
    }
}

@Test func stdlibCLIContract() throws {
    for row in try contracts() where !row.swiftOnly {
        let delimiter = row.input.source.hasPrefix("-") ? ["--"] : []
        let options = row.input.request.map { ["--form", $0.form.rawValue] } ?? []
        let timezones: [String?] = row.timezones.isEmpty ? [nil] : row.timezones.map(Optional.some)
        for timezone in timezones {
            let result = try cli(delimiter + [row.input.source, "--json"] + options, timezone: timezone)
            #expect(result.exit == row.cliExit, Comment(rawValue: row.id))
            #expect(result.error.isEmpty, Comment(rawValue: row.id))
            var actual = try result.record()
            actual["visibleConditions"] = (actual["conditions"] as? [[String: Any]] ?? []).filter { $0["vanished"] as? Bool == true }
            try row.check(actual)
        }
    }
}

@Test func legacyEvalCLICompatibility() throws {
    let success = try cli(["2+2", "1/3"])
    #expect(success.exit == 0 && success.output == "4\n1 ∕ 3\n")
    #expect(success.error.isEmpty, "Unexpected stderr: \(success.error)")
    let unary = try cli(["--pi", "--sqrt(4)", "--x", "--xy"])
    #expect(unary.exit == 0 && unary.output == "π\n2\nx\nxy\n")
    let assignment = try cli(["x=2", "0.1+0.2=0.3", "0.1+0.2=0.4"])
    #expect(assignment.exit == 0 && assignment.output == "x = 2\ntrue\nfalse\n" && assignment.error.isEmpty)
    let defaults = try cli(["0.375", "6.02e23*2", "100 km/h to m/s"])
    #expect(defaults.exit == 0 && defaults.output == "0.375\n1.204 × 10²⁴\n≈ 27.7778 m/s\n")
    #expect(defaults.error.isEmpty, "Unexpected stderr: \(defaults.error)")
    let usage = try cli([])
    #expect(usage.exit == 2 && usage.output.isEmpty && usage.error.hasPrefix("usage:") && usage.error.split(separator: "\n").count == 1)
    let failed = try cli(["2+2", "5 kg+3 m", "2"])
    #expect(failed.exit == 1 && failed.output == "4\n")
    #expect(failed.error.hasPrefix("5 kg+3 m: ") && failed.error.split(separator: "\n").count == 1)
}

@Test func typedFormsAndCLIUseSamePayload() async throws {
    let typed = await Engine().evaluate(EvaluationInput("255 to hex"))
    let cliResult = try cli(["255", "--form", "hex", "--json"])
    let actual = try cliResult.record()
    #expect(cliResult.exit == 0)
    #expect(typed.requested?.form == .hex && typed.selected == .hex && typed.selectedBy == .explicit)
    #expect(typed.view?.text == actual["answer"] as? String)
    #expect(typed.view?.copyText == actual["copy"] as? String)
    #expect(typed.rowForms.map(\.rawValue) == actual["rowForms"] as? [String])
    #expect(typed.namedForms.map(\.rawValue) == actual["namedForms"] as? [String])
    #expect(typed.metadata.retainedFidelity.rawValue == actual["retainedFidelity"] as? String)
}

@Test func resolverFormatsAValueWithoutReevaluation() async throws {
    let operations = Mutex<[Engine.NativeOperation]>([])
    let resolver = Resolver(engine: Engine(observeNative: { operation in
        operations.withLock { $0.append(operation) }
    }))
    let exact = await resolver.evaluate(EvaluationInput("255"))
    let value = try #require(exact.value)
    var resolution = exact
    for (form, expected) in [(FormID.hex, "0xFF"), (.binary, "0b11111111"), (.decimal, "255")] {
        resolution = await resolver.view(FormRequest(form), of: resolution)
        #expect(resolution.value === value)
        #expect(resolution.view?.text == expected)
    }
    #expect(operations.withLock { $0 } == [.evaluate, .format, .format, .format])
}

@Test func jsonFormReportsRetainedAndDisplayedFidelity() throws {
    let repeating = try cli(["1/7+1/3", "--json", "--form", "decimal"]).record()
    #expect(repeating["retainedFidelity"] as? String == "exact")
    #expect(repeating["displayFidelity"] as? String == "exact")
    let rounded = try cli(["sqrt(2)", "--json", "--form", "decimal"]).record()
    #expect(rounded["retainedFidelity"] as? String == "exact")
    #expect(rounded["displayFidelity"] as? String == "rounded")
}

@Test func cliRejectsDuplicateAndUnknownFlags() throws {
    for arguments in [
        ["1", "--form", "hex", "--form", "binary"], ["1", "--form", "nosuch"],
        ["1", "--json", "--json"], ["1", "--json", "--unrecognized"], ["1", "--form"], ["--json"],
        ["1", "--json", "2"], ["-2", "--json"],
    ] {
        let result = try cli(arguments)
        #expect(result.exit == 2 && result.output.isEmpty && result.error.hasPrefix("usage:"), Comment(rawValue: arguments.joined(separator: " ")))
    }
    let escaped = try cli(["--", "-2", "--json"])
    #expect(escaped.exit == 0)
    #expect(try escaped.record()["answer"] as? String == "−2")
}

@Test func cliInapplicableFormFallsBack() throws {
    let plain = try cli(["x", "--form", "hex"])
    #expect(plain.exit == 1 && plain.output == "x\n" && plain.error == "x: Hex needs a whole number\n")
    let same = try cli(["255 to hex", "--form", "hex", "--json"])
    #expect(same.exit == 0)
    let conflict = try cli(["255 to hex", "--form", "binary", "--json"])
    #expect(conflict.exit == 1 && conflict.error.isEmpty)
    let record = try conflict.record()
    #expect(record["answer"] as? String == "255")
    let status = try #require(record["status"] as? [String: Any])
    #expect(status["code"] as? String == "pick-one")
    #expect(status["message"] as? String == "Pick one: hex or binary")
}

@Test func cliStdinStreamKeepsOrder() throws {
    let result = try cli(["--json", "--form", "hex", "-"], stdin: Data("255\r\n2+2\n-2".utf8))
    #expect(result.exit == 0 && result.error.isEmpty)
    let rows = try result.records()
    #expect(rows.map { $0["input"] as? String } == ["255", "2+2", "-2"])
    #expect(rows.map { $0["answer"] as? String } == ["0xFF", "0x4", "−0x2"])
    let empty = try cli(["--json", "-"])
    #expect(empty.exit == 0 && empty.output.isEmpty && empty.error.isEmpty)
    let assignment = try cli(["--json", "-"], stdin: Data("x=2\nx\n".utf8))
    let isolated = try assignment.records()
    #expect(assignment.exit == 0 && assignment.error.isEmpty)
    #expect(isolated.map { $0["intent"] as? String } == ["assign", "evaluate"])
    #expect(isolated.map { $0["answer"] as? String } == ["2", "x"])
}

@Test func cliStdinStreamRecoversAfterBadLine() throws {
    var input = Data([10, 0xff, 10])
    input.append(Data(repeating: 49, count: EvaluationInput.maxBytes + 2))
    input.append(contentsOf: [10])
    input.append(Data("a\u{0}b\n2+2\n".utf8))
    let result = try cli(["--json", "-"], stdin: input)
    #expect(result.exit == 1 && result.error.isEmpty)
    let rows = try result.records()
    try #require(rows.count == 5)
    for row in rows.dropLast() {
        #expect(row["answer"] is NSNull)
        let status = try #require(row["status"] as? [String: Any])
        #expect(status["validity"] as? String == "invalidInput")
    }
    #expect(rows[0]["input"] as? String == "")
    #expect(rows[1]["input"] is NSNull && rows[2]["input"] is NSNull)
    #expect((rows[2]["status"] as? [String: Any])?["code"] as? String == "size-limit")
    #expect(rows[4]["answer"] as? String == "4")
}

@Test func typedRequestCancellationBeforeNativeWork() async {
    let (entered, crossing) = AsyncStream.makeStream(of: Void.self)
    let resume = DispatchSemaphore(value: 0)
    let engine = Engine(observeNative: { operation in
        guard operation == .evaluate else { return }
        crossing.yield()
        resume.wait()
    })
    let task = Task { await engine.evaluate(EvaluationInput("2+2")) }
    var iterator = entered.makeAsyncIterator()
    _ = await iterator.next()
    task.cancel()
    resume.signal()
    let cancelled = await task.value
    #expect(cancelled.status.request == .cancelled && cancelled.view == nil)
    let resolver = Resolver()
    let previous = await resolver.evaluate(EvaluationInput("2+2"))
    #expect(previous.view?.text == "4")
    let cancelledView = await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await resolver.view(FormRequest(.latex), of: previous)
    }.value
    #expect(cancelledView.status.request == .cancelled && cancelledView.selected == .exact)
    #expect(cancelledView.view?.text == "4")
}

@Test func typedFormPreservesExplicitUnitQuantities() async throws {
    let resolver = Resolver()
    let quantity = await resolver.evaluate(EvaluationInput("50 m / s", request: FormRequest(.combined)))
    #expect(quantity.metadata.kind == .quantity)
    #expect(quantity.view?.text == "50 m ∕ s" && quantity.status.info?.code == "form-not-applicable")
    let power = await resolver.evaluate(EvaluationInput("5 m^2", request: FormRequest(.factored)))
    #expect(power.metadata.kind == .quantity && power.view?.text == "5 m²")
    let algebra = await resolver.evaluate(EvaluationInput("(t^3+2)/(t-1)", request: FormRequest(.longDivision)))
    #expect(algebra.metadata.kind == .rationalExpression && algebra.selected == .longDivision)
    #expect(algebra.view?.text == "t² + t + 1 + 3 ∕ (t − 1)")
    let written = await resolver.evaluate(EvaluationInput("5 km to decimal"))
    let requested = await resolver.evaluate(EvaluationInput("5 km", request: FormRequest(.decimal)))
    #expect(requested.status.successful && written.status.successful)
    #expect(requested.view?.text == "5 km" && requested.rowForms == written.rowForms)
    let unitMatrix = await resolver.evaluate(EvaluationInput("[1 m,2 m;3 m,4 m]"))
    #expect(unitMatrix.metadata.kind == .matrix)
}

@Test func cliMathematicalOutcomesCarryEvidence() throws {
    for (source, validity, coverage, code, exit) in [
        ("0/0", "undefined", nil, "undefined", 0),
        ("solve(0/0=0/0,x)", "undefined", nil, "undefined", 0),
        ("gamma(0)", "undefined", nil, "undefined", 0),
        ("tan(pi/2)", "undefined", nil, "undefined", 0),
        ("1+tan(90 deg)", "undefined", nil, "undefined", 0),
        ("zeta(1)", "undefined", nil, "undefined", 0),
        ("gamma(3 km)", "invalidInput", nil, "invalid-input", 1),
        ("solve x^2+1=0", "valid", "proved-empty", "proved-empty", 0),
        ("solve sin(x)=x-100", "valid", "searched", "search-miss", 0),
        ("solve(cos(x+i)=cosh(1),x)", "unsupported", nil, "unsupported", 1),
    ] as [(String, String, String?, String, Int32)] {
        let result = try cli([source, "--json"])
        #expect(result.exit == exit, Comment(rawValue: source))
        let status = try #require(try result.record()["status"] as? [String: Any])
        #expect(status["validity"] as? String == validity, Comment(rawValue: source))
        #expect(status["coverage"] as? String == coverage, Comment(rawValue: source))
        #expect(status["code"] as? String == code, Comment(rawValue: source))
        if coverage == "searched" { #expect(status["range"] as? [String] == ["-20", "20"]) }
    }
}
