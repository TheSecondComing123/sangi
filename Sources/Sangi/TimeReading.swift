import Foundation

extension Reading {
    /// Recognize temporal syntax before the native calculator can normalize an
    /// invalid civil date or assign a local zone to an unqualified timestamp.
    static func timeReading(_ source: String, bindings: [String: EngineValue], explicit: FormID?) -> TimeReading? {
        let hasTimeBindings = bindings.values.contains { $0.temporal != nil }
        let head = source.prefix(TimeReading.limit + 1)
        guard explicit?.isTemporal == true || hasTimeBindings || head.firstMatch(of: TimeReading.marker) != nil ||
            head.firstMatch(of: TimeReading.isoToken) != nil else { return nil }

        let text = Reading.trimmed(source[...])
        let assignment = Reading.assignmentIntent(in: source)
        var body = text
        if case .assign(_, let rhs) = assignment { body = trimmed(rhs) }
        var spans: [WordSpan] = []
        if let filler = body.prefixMatch(of: Words.leadingFiller) {
            spans.append(WordSpan(range: NSRange(filler.1.indicesRange, in: source), kind: .filler))
            body = body[filler.range.upperBound...]
        }
        if body.last == "?" {
            spans.append(WordSpan(range: NSRange(body.suffix(1).indicesRange, in: source), kind: .filler))
            body = trimmed(body.dropLast())
        }
        guard body.utf8.count <= TimeReading.limit else {
            let marked = head.prefixMatch(of: TimeReading.leadingMarker) != nil ||
                explicit?.isTemporal == true || head.firstMatch(of: TimeReading.marker) != nil ||
                head.firstMatch(of: TimeReading.isoToken) != nil
            return marked ? TimeReading(intent: .evaluate, outcome: .sizeLimit) : nil
        }

        let cuts = Reading.conversions(in: source, range: body.indicesRange, isFunction: { name in
            let key = name.lowercased()
            return key == "date" || key == "days" || key == "timestamp"
        })
        // The phrase “days from … to …” owns its first “to”.
        let skip = body.prefixMatch(of: /days\s+from\s+/.ignoresCase()) == nil ? 0 : 1
        let suffixes = Array(cuts.dropFirst(skip))
        var operand = trimmed(body[..<(suffixes.first?.lowerBound ?? body.endIndex)])
        let weekday = operand.prefixMatch(of: /(?:the\s+)?(weekday|day\s+of\s+(?:the\s+)?week)\s+(?:(of)\s+)?/.ignoresCase())
        if let weekday {
            spans.append(WordSpan(range: NSRange(weekday.1.indicesRange, in: source), kind: .formWord))
            if let filler = weekday.2 {
                spans.append(WordSpan(range: NSRange(filler.indicesRange, in: source), kind: .filler))
            }
            operand = operand[weekday.range.upperBound...]
        }
        if let clause = operand.prefixMatch(of: /days\s+(from|until)\b/.ignoresCase()) {
            spans.append(WordSpan(range: NSRange(clause.1.indicesRange, in: source), kind: .filler))
            if skip == 1, let separator = cuts.first {
                let connector = trimmed(source[separator])
                spans.append(WordSpan(range: NSRange(connector.indicesRange, in: source), kind: .filler))
            }
        }
        let targets = suffixes.enumerated().map { i, cut in
            trimmed(source[cut.upperBound..<(i + 1 < suffixes.count ? suffixes[i + 1].lowerBound : body.endIndex)])
        }
        let words = zip(targets, suffixes).map { Words.target($0, after: source[$1]) }
        let forms = words.compactMap { $0?.id }
        let form = forms.first ?? explicit ?? (weekday == nil ? nil : .weekday)
        let dateContext = form == .date || form == .isoDate || form == .weekday
        let isBareClock = operand.wholeMatch(of: ElapsedDuration.clockLiteral) != nil
        let tokens = operand.matches(of: Reading.token)
        let quoted = tokens.filter { $0.0.first == "'" || $0.0.first == "\"" }.map(\.range)
        let literals = operand.matches(of: TimeReading.isoToken).filter { match in
            let start = match.range.lowerBound
            if start > operand.startIndex {
                let previous = operand[operand.index(before: start)]
                if previous.isLetter || previous.isNumber || previous == "_" || previous == "." { return false }
            }
            return !quoted.contains { $0.overlaps(match.range) }
        }
        // Check actual tokens for typed bindings and reserved names.
        let marked = operand.prefixMatch(of: TimeReading.leadingMarker) != nil ||
            !literals.isEmpty ||
            bindings["ans"]?.temporal != nil && Reading.usesLeadingOperator(String(operand)) ||
            tokens.contains { token in
                let name = token.0.lowercased()
                let next = operand[token.range.upperBound...].drop(while: \.isWhitespace).first
                return bindings[String(token.0)]?.temporal != nil ||
                    (name == "today" && bindings[String(token.0)] == nil) ||
                    (["date", "days", "timestamp", "epoch"].contains(name) && next == "(")
            } || operand.firstMatch(of: TimeReading.markedClock).map { clock in
                !quoted.contains { $0.overlaps(clock.range) }
            } == true
        let durationRequested = forms.contains(.duration) || explicit == .duration
        guard marked || weekday != nil || durationRequested else { return nil }
        if let fix = InputDiagnostic.dateOffset(in: source, source: operand), let message = fix.message {
            return TimeReading(intent: assignment ?? .evaluate, outcome: .invalid(message), issue: fix)
        }
        for literal in literals {
            spans.append(WordSpan(range: NSRange(literal.range, in: source), kind: .temporal))
        }

        var written: [(FormID, Range<String.Index>)] = []
        var unit: ElapsedDuration.Unit?
        var precision: FormRequest.Parameter?
        var issue: InputDiagnostic?
        var unknown: Substring?
        for (index, target) in targets.enumerated() {
            let clause = suffixes[index].lowerBound..<target.endIndex
            if let targetPrecision = Words.precision(target, defaultPlaces: MathOptions().decimalPlaces) {
                written.append((.decimal, clause))
                spans.append(WordSpan(range: NSRange(target.indicesRange, in: source), kind: .formWord))
                switch targetPrecision {
                case .valid(let parameter): precision = parameter
                case .invalid(let message): issue = .issue(message, in: source, on: target.indicesRange, error: false)
                }
            } else if let word = words[index], let id = word.id, !word.nativeUnit {
                written.append((id, clause))
                spans.append(WordSpan(range: NSRange(word.phrase.indicesRange, in: source), kind: .formWord))
                spans += word.filler.map { WordSpan(range: NSRange($0.indicesRange, in: source), kind: .filler) }
            } else if let choice = ElapsedDuration.Unit(word: target), written.isEmpty {
                unit = choice
            } else {
                unknown = target
                break
            }
        }

        var reading = TimeReading(intent: assignment ?? .evaluate, outcome: .invalid("Enter a date, duration or timestamp"),
                                  written: written.first?.0 ?? (weekday != nil && explicit == nil ? .weekday : nil),
                                  unit: unit, spans: spans, issue: issue,
                                  precision: precision, marked: marked)
        var names = written.map { Words.byID[$0.0]!.canonical }
        if let explicit, !written.isEmpty { names.append(Words.byID[explicit]!.canonical) }
        if names.count > 1 {
            let message = "Pick one: " + names.joined(separator: " or ")
            let removal = written.count > 1 ? written[0].1.lowerBound..<written.last!.1.lowerBound : nil
            reading.conflict = .issue(message, in: source, on: body.indicesRange,
                                      replacing: removal, with: "", label: "Keep last form", example: "", error: false)
            reading.written = nil
            reading.precision = nil
        }
        if let unknown {
            if unknown.isEmpty || Words.isPartialForm(unknown) || ElapsedDuration.Unit.allCases.contains(where: {
                $0.rawValue.hasPrefix(Words.spelling(unknown))
            }) {
                reading.outcome = .draft(operand, dateContext: dateContext || marked, durationRequested: durationRequested || isBareClock)
            } else {
                let correction = Words.correction(for: unknown)
                let message = "Unknown form or unit `\(unknown)`" + (correction.map { ". Did you mean `\($0)`?" } ?? "")
                reading.issue = .issue(message, in: source, on: unknown.indicesRange,
                                       replacing: correction == nil ? nil : unknown.indicesRange,
                                       with: correction ?? "", label: correction.map { "Change to \($0)" } ?? "Change to", example: "")
                reading.outcome = .invalid(message)
            }
        } else {
            reading.outcome = .expression(operand, dateContext: dateContext || marked, durationRequested: durationRequested)
        }
        return reading
    }
}

struct TimeReading {
    static let limit = 4096
    static var marker: Regex<Substring> {
        /\b(?:today|date\s*(?:\(|[0-9])|days\s*(?:\(|(?:from|until)\b)|(?:calendar\s+days|epoch|timestamp|duration|elapsed|h:mm:ss|weekday|day\s+of|iso\s+date)\b)|[0-9]{4}-[0-9]{2}-[0-9]{2}(?:[Tt,]|\s)/.ignoresCase()
    }
    static var leadingMarker: Regex<Substring> {
        /(?:(?:date|days|timestamp|epoch)\s*\(|(?:date\s+[0-9]|days\s+(?:from|until)\b|epoch\s+|timestamp\s+|calendar\s+days\s+)|[+−-]?[0-9]+:[0-9:]+(?:\.[0-9]+)?\s+duration\b)/.ignoresCase()
    }
    static var isoToken: Regex<Substring> {
        /[0-9]{4}-[0-9]{2}-[0-9]{2}(?:[Tt][0-9:.]*(?:[Zz]|[+-][0-9]{2}:[0-9]{2})?)?(?![\p{L}\p{Nd}_.])/
    }
    static var markedClock: Regex<Substring> {
        /[+−-]?[0-9]+:[0-9:]+(?:\.[0-9]+)?\s+duration\b/.ignoresCase()
    }
    static var timestampPrefix: Regex<Substring> { /[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt]/ }

    enum Outcome {
        case expression(Substring, dateContext: Bool, durationRequested: Bool)
        case draft(Substring, dateContext: Bool, durationRequested: Bool)
        case invalid(String)
        case sizeLimit
    }

    let intent: LineIntent
    var outcome: Outcome
    var written: FormID?
    var unit: ElapsedDuration.Unit?
    var spans: [Reading.WordSpan] = []
    var conflict: InputDiagnostic?
    var issue: InputDiagnostic?
    var precision: FormRequest.Parameter?
    var marked = false
}

/// Small additive grammar. Its callers admit at most 4096 bytes and the grammar
/// bounds recursive parentheses, function calls, and steps through the input.
struct TimeExpression {
    enum Failure: Error {
        case syntax(String), outOfRange

        var message: String {
            switch self {
            case .syntax(let message): message
            case .outOfRange: "Date, duration or timestamp is out of range"
            }
        }
    }

    private enum Operand {
        case value(TemporalValue)
        case time(ElapsedDuration, wholeDays: Int?)
    }

    /// The native engine still diagnoses dates placed in a matrix or other
    /// legacy call. Let it see those operands only after strict validation.
    static func nativeNestedDates(_ source: Substring, bindings: [String: EngineValue]) -> Bool {
        let hasOuterCall = source.prefixMatch(of: /([\p{L}_][\p{L}\p{Nd}_]*)\s*\(/).map {
            !["date", "days", "epoch", "timestamp"].contains($0.1.lowercased())
        } == true
        guard hasOuterCall || source.first == "[" else { return false }
        let constructor = /\bdate\s*\(\s*([0-9]{1,4})\s*,\s*([0-9]{1,2})\s*,\s*([0-9]{1,2})\s*\)/.ignoresCase()
        let dates = source.matches(of: constructor)
        guard !dates.isEmpty, dates.allSatisfy({ date in
            let before = source[..<date.range.lowerBound].last { !$0.isWhitespace }
            let after = source[date.range.upperBound...].first { !$0.isWhitespace }
            guard let before, "([,;".contains(before), let after, "),;]".contains(after) else { return false }
            return CivilDate(year: Int(date.1)!, month: Int(date.2)!, day: Int(date.3)!) != nil
        }) else { return false }
        let remaining = source.replacing(constructor) { _ in " " }
        return remaining.firstMatch(of: TimeReading.marker) == nil &&
            (bindings.values.allSatisfy { $0.temporal == nil } ||
             remaining.matches(of: Reading.token).allSatisfy { bindings[String($0.0)]?.temporal == nil })
    }

    private var rest: Substring
    private let clock: @Sendable () -> Date
    private lazy var today = CivilDate.today(at: clock())
    private let bindings: [String: EngineValue]
    private(set) var references: Set<String> = []
    private(set) var usedToday: CivilDate?
    private(set) var assumedUTC = false

    var note: String? {
        let notes = [usedToday.map { "Today is \($0.iso) in UTC" }, assumedUTC ? "Read as UTC" : nil].compactMap { $0 }
        return notes.isEmpty ? nil : notes.joined(separator: " · ")
    }
    private var operations = 0

    init(_ source: Substring, clock: @escaping @Sendable () -> Date, bindings: [String: EngineValue]) {
        rest = source
        self.clock = clock
        self.bindings = bindings
    }

    mutating func parse(dateContext: Bool, durationContext: Bool) throws -> TemporalValue {
        if Reading.usesLeadingOperator(String(rest)), bindings["ans"]?.temporal != nil {
            rest = Substring("ans " + rest)
        }
        let answer: TemporalValue
        if take(/days\s+until\s+/.ignoresCase()) != nil {
            let end = try expression(depth: 0, dateContext: true, durationContext: false)
            guard case .value(.date(let date)) = end else { throw Failure.syntax("Days until needs a calendar date") }
            answer = .days(date.day - (try currentDate()).day)
        } else if take(/days\s+from\s+/.ignoresCase()) != nil {
            let first = try expression(depth: 0, dateContext: true, durationContext: false)
            guard take(/to\b\s*/.ignoresCase()) != nil else { throw Failure.syntax("Write days from one date to another") }
            let last = try expression(depth: 0, dateContext: true, durationContext: false)
            answer = try distance(first, last)
        } else {
            let operand = try expression(depth: 0, dateContext: dateContext, durationContext: durationContext)
            switch operand {
            case .value(let value): answer = value
            case .time(let duration, _) where durationContext: answer = .duration(duration)
            default: throw Failure.syntax("Choose a date, duration or timestamp")
            }
        }
        guard rest.isEmpty else { throw Failure.syntax("Use whole days with dates or elapsed time with timestamps") }
        return answer
    }

    private mutating func expression(depth: Int, dateContext: Bool, durationContext: Bool) throws -> Operand {
        guard depth <= 16 else { throw Failure.syntax("Too many nested date or time operations") }
        var result = try atom(depth: depth, dateContext: dateContext, durationContext: durationContext)
        while let operation = take(/[+−-]/) {
            operations += 1
            guard operations <= 64 else { throw Failure.syntax("Use at most 64 date or time operations") }
            let right = try atom(depth: depth, dateContext: dateContext, durationContext: durationContext)
            result = try combine(result, right, subtracting: operation.0 != "+")
        }
        return result
    }

    private mutating func atom(depth: Int, dateContext: Bool, durationContext: Bool) throws -> Operand {
        if take(/\(/) != nil {
            let inner = try expression(depth: depth + 1, dateContext: dateContext, durationContext: durationContext)
            guard take(/\)/) != nil else { throw Failure.syntax("Add a closing parenthesis") }
            return inner
        }
        if let word = take(/today\b/.ignoresCase()) {
            let name = String(word.0)
            if let value = bindings[name]?.temporal {
                references.insert(name)
                return .value(value)
            }
            guard bindings[name] == nil else { throw Failure.syntax("Expected a calendar date") }
            return .value(.date(try currentDate()))
        }
        if take(/calendar\s+days\s+/.ignoresCase()) != nil {
            guard let match = take(/[+−-]?[0-9]{1,7}/), let count = Self.integer(match.0), abs(count) <= 3_652_058 else {
                throw Failure.outOfRange
            }
            return .value(.days(count))
        }
        if take(/days\s*\(/.ignoresCase()) != nil {
            let first = try expression(depth: depth + 1, dateContext: true, durationContext: false)
            guard take(/,/) != nil else { throw Failure.syntax("Write days(start, end)") }
            let last = try expression(depth: depth + 1, dateContext: true, durationContext: false)
            guard take(/\)/) != nil else { throw Failure.syntax("Write days(start, end)") }
            return .value(try distance(first, last))
        }
        if take(/date\s*\(/.ignoresCase()) != nil {
            if let date = take(CivilDate.isoLiteral), take(/\)/) != nil {
                return .value(.date(try civil(date.0)))
            }
            guard let year = take(/[0-9]{1,4}/), take(/,/) != nil, let month = take(/[0-9]{1,2}/),
                  take(/,/) != nil, let day = take(/[0-9]{1,2}/), take(/\)/) != nil else {
                throw Failure.syntax("Write date(year, month, day)")
            }
            guard let date = CivilDate(year: Int(year.0)!, month: Int(month.0)!, day: Int(day.0)!) else {
                throw Failure.syntax("Invalid Gregorian date")
            }
            return .value(.date(date))
        }
        if take(/date\s+/.ignoresCase()) != nil {
            guard let date = take(CivilDate.isoLiteral) else { throw Failure.syntax("Write date YYYY-MM-DD") }
            return .value(.date(try civil(date.0)))
        }
        if let prefix = take(/(?:epoch|timestamp)(\s*\(|\s+)/.ignoresCase()) {
            let call = prefix.1.contains("(")
            let instant: FixedInstant
            if rest.prefixMatch(of: TimeReading.timestampPrefix) != nil {
                instant = try timestamp()
            } else {
                guard let seconds = take(/[+−-]?[0-9]{1,20}(?:\.[0-9]{1,9})?(?![0-9.])/),
                      let ticks = ElapsedDuration.seconds(seconds.0) else {
                    throw Failure.syntax("Use epoch seconds or a timestamp with Z or a numeric offset")
                }
                let unit = take(/(?:ms|s|milliseconds?|seconds?)\b/.ignoresCase()).flatMap { ElapsedDuration.Unit(word: $0.0) }
                let scale: Int128 = unit == .ms ? 1000 : 1
                guard ticks.isMultiple(of: scale), let value = FixedInstant(ticks: ticks / scale) else { throw Failure.outOfRange }
                instant = value
            }
            if call, take(/\)/) == nil { throw Failure.syntax("Add a closing parenthesis") }
            return .value(.instant(instant))
        }
        if rest.prefixMatch(of: TimeReading.timestampPrefix) != nil {
            return .value(.instant(try timestamp()))
        }
        if dateContext, let date = take(/[0-9]{4}-[0-9]{2}-[0-9]{2}(?![\p{L}\p{Nd}_.])/) {
            return .value(.date(try civil(date.0)))
        }
        if let clock = take(ElapsedDuration.clockLiteral) {
            let marked = take(/duration\b/.ignoresCase()) != nil
            guard marked || durationContext, let duration = ElapsedDuration(clock: clock) else {
                throw Failure.syntax("Use h:mm:ss duration with minutes and seconds from 00 to 59")
            }
            return .value(.duration(duration))
        }
        if let amount = take(/([+−-]?[0-9]{1,20}(?:\.[0-9]{1,9})?)\s*weeks?\b/.ignoresCase()) {
            guard let ticks = ElapsedDuration.seconds(amount.1),
                  let duration = ElapsedDuration(ticks: ticks * 604_800) else { throw Failure.outOfRange }
            let days = duration.ticks.isMultiple(of: ElapsedDuration.day)
                ? Int(exactly: duration.ticks / ElapsedDuration.day) : nil
            return .time(duration, wholeDays: days)
        }
        if let amount = take(/([+−-]?[0-9]{1,20}(?:\.[0-9]{1,9})?)\s*([a-zA-Z]+)\b/),
           let unit = ElapsedDuration.Unit(word: amount.2), let ticks = ElapsedDuration.seconds(amount.1),
           let duration = unit.duration(scaled: ticks) {
            let wholeDays = unit == .day && ticks.isMultiple(of: ElapsedDuration.second) ? Int(exactly: ticks / ElapsedDuration.second) : nil
            return .time(duration, wholeDays: wholeDays)
        }
        if let name = take(Reading.name), let value = bindings[String(name.0)]?.temporal {
            references.insert(String(name.0))
            return .value(value)
        }
        throw Failure.syntax("Enter a date, duration or timestamp")
    }

    private mutating func timestamp() throws -> FixedInstant {
        guard let parts = take(/([0-9]{4}-[0-9]{2}-[0-9]{2})[Tt]([0-9]{2}):([0-9]{2})(?::([0-9]{2}(?:\.[0-9]{1,9})?))?([Zz]|[+-][0-9]{2}:[0-9]{2})?(?![\p{L}\p{Nd}:.])/),
              let seconds = ElapsedDuration.seconds(parts.4 ?? "0") else {
            throw Failure.syntax("Use YYYY-MM-DDThh:mm[:ss] with an optional UTC offset")
        }
        let date = try civil(parts.1)
        guard seconds < 60 * ElapsedDuration.second else { throw Failure.syntax("Timestamp seconds must be below 60") }
        let zone = parts.5 ?? "Z"
        assumedUTC = assumedUTC || parts.5 == nil
        var offset = 0
        if zone.count > 1 {
            let hours = Int(zone.dropFirst().prefix(2))!, minutes = Int(zone.suffix(2))!
            guard hours < 24, minutes < 60 else { throw Failure.syntax("Invalid UTC offset") }
            // RFC 3339 uses −00:00 when the local offset is unknown.
            guard zone != "-00:00" else { throw Failure.syntax("Use Z when the UTC offset is known to be zero") }
            offset = (hours * 60 + minutes) * (zone.first == "-" ? -1 : 1)
        }
        guard let instant = FixedInstant(date: date, hour: Int(parts.2)!, minute: Int(parts.3)!, second: seconds, offset: offset) else {
            throw Failure.syntax("Timestamp is outside the supported date or clock range")
        }
        return instant
    }

    private mutating func take<T>(_ pattern: Regex<T>) -> Regex<T>.Match? {
        guard let match = rest.prefixMatch(of: pattern) else { return nil }
        rest = rest[match.range.upperBound...].drop(while: \.isWhitespace)
        return match
    }

    private static func integer(_ text: Substring) -> Int? {
        Int(text.replacingOccurrences(of: "−", with: "-"))
    }

    private mutating func currentDate() throws -> CivilDate {
        guard let date = today else { throw Failure.outOfRange }
        usedToday = date
        return date
    }

    private func civil(_ text: Substring) throws -> CivilDate {
        guard let date = CivilDate(iso: text) else { throw Failure.syntax("Invalid Gregorian date") }
        return date
    }

    private func distance(_ start: Operand, _ end: Operand) throws -> TemporalValue {
        guard case .value(.date(let first)) = start, case .value(.date(let last)) = end else {
            throw Failure.syntax("Days needs two calendar dates")
        }
        return .days(abs(last.day - first.day))
    }

    private func combine(_ left: Operand, _ right: Operand, subtracting: Bool) throws -> Operand {
        let sign = subtracting ? -1 : 1
        func days(_ operand: Operand) -> Int? {
            switch operand {
            case .time(_, let days): days
            case .value(.days(let days)): days
            default: nil
            }
        }
        func elapsed(_ operand: Operand) -> ElapsedDuration? {
            switch operand {
            case .time(let elapsed, _), .value(.duration(let elapsed, _)): elapsed
            default: nil
            }
        }
        switch (left, right) {
        case (.value(.date(let a)), .value(.date(let b))) where subtracting:
            return .value(.days(a.day - b.day))
        case (.value(.date(let date)), _) where days(right) != nil:
            guard let shifted = date.adding(sign * days(right)!) else { throw Failure.outOfRange }
            return .value(.date(shifted))
        case (.value(.instant(let a)), .value(.instant(let b))) where subtracting:
            return .value(.duration(ElapsedDuration(ticks: a.ticks - b.ticks)!))
        case (.value(.instant(let instant)), _) where elapsed(right) != nil:
            guard let shifted = FixedInstant(ticks: instant.ticks + Int128(sign) * elapsed(right)!.ticks, offset: instant.offset) else {
                throw Failure.outOfRange
            }
            return .value(.instant(shifted))
        case (.value(.duration), _), (_, .value(.duration)), (.time, .time):
            guard let a = elapsed(left), let b = elapsed(right) else { throw Failure.syntax("Use two elapsed durations") }
            guard let sum = ElapsedDuration(ticks: a.ticks + Int128(sign) * b.ticks) else { throw Failure.outOfRange }
            return .value(.duration(sum))
        default:
            throw Failure.syntax("Use whole days with dates or elapsed time with timestamps")
        }
    }
}
