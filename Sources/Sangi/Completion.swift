import Foundation

struct UnitChoice: Sendable {
    let symbol: String
    let name: String

    init(_ symbol: String, _ name: String) {
        self.symbol = symbol
        self.name = name
    }

    // Common offline units. Engine decides whether each candidate fits the conversion source.
    static let choices: [Self] = [
        .init("km", "kilometre"), .init("kg", "kilogram"), .init("kWh", "kilowatt-hour"),
        .init("kHz", "kilohertz"), .init("m/s", "metre per second"), .init("mph", "mile per hour"),
        .init("kn", "knot"), .init("ft/s", "foot per second"), .init("km/h", "kilometre per hour"),
        .init("m", "metre"), .init("cm", "centimetre"), .init("mm", "millimetre"),
        .init("ft", "foot"), .init("in", "inch"), .init("yd", "yard"), .init("mi", "mile"),
        .init("g", "gram"), .init("mg", "milligram"), .init("lb", "pound"), .init("oz", "ounce"),
        .init("s", "second"), .init("ms", "millisecond"), .init("min", "minute"), .init("h", "hour"),
        .init("day", "day"), .init("°C", "degrees Celsius"), .init("°F", "degrees Fahrenheit"), .init("K", "kelvin"),
        .init("L", "litre"), .init("mL", "millilitre"), .init("gal", "US gallon"),
        .init("m²", "square metre"), .init("ft²", "square foot"), .init("ha", "hectare"),
        .init("N", "newton"), .init("J", "joule"), .init("W", "watt"), .init("Pa", "pascal"),
        .init("bar", "bar"), .init("psi", "pounds per square inch"), .init("Hz", "hertz"),
        .init("rad", "radian"), .init("°", "degree"), .init("B", "byte"), .init("MiB", "mebibyte"),
        .init("Δ°C", "degree Celsius difference"), .init("Δ°F", "degree Fahrenheit difference"),
    ]
}

struct ArgumentHint: Equatable {
    let entry: LibraryEntry
    let index: Int
    var showOverloads = false

    var argument: String {
        if index == entry.arguments.count, let optional = entry.optionalArgument { return optional }
        return entry.arguments[min(index, entry.arguments.count - 1)]
    }
    var note: String? { index == entry.arguments.count - 1 ? entry.lastArgumentNote : nil }
    var label: String {
        if showOverloads { return LibraryEntry.inverseCompletions.map(\.template).joined(separator: " · ") }
        return note.map { "\(argument) \($0)" } ?? "Argument \(index + 1): \(argument)"
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entry.id == rhs.entry.id && lhs.index == rhs.index && lhs.showOverloads == rhs.showOverloads
    }
}

enum Completion: Equatable {
    case word(String)
    case unit(String)
    case target(source: String, prefix: String)

    var prefix: String {
        switch self {
        case .word(let prefix), .unit(let prefix), .target(_, let prefix): prefix
        }
    }

    static func atEnd(of input: String) -> Self? {
        guard input.utf16.count <= Reading.previewLimit else { return nil }
        if Reading.endsWithSolveTarget(input) { return nil }
        if let match = input.firstMatch(of: /(?:\s+(?:to|in|as|into)\s+|\s*(?:→|->)\s*)[\p{L}°µ0-9²³\/^\s-]{0,64}$/.ignoresCase()),
           let connector = Reading.solveAwareConversions(in: input, body: input[...]).last, match.range.overlaps(connector),
           Reading.percentChange(in: input) == nil {
            guard Words.arrows.contains(String(input[connector])) ||
                    connector.upperBound < input.endIndex && input[connector.upperBound].isWhitespace else { return nil }
            let head = input[..<connector.lowerBound]
            guard let end = head.lastIndex(where: { !$0.isWhitespace }) else { return nil }
            var prefix = input[connector.upperBound...].drop(while: \.isWhitespace)
            if let article = prefix.prefixMatch(of: Words.article) { prefix = prefix[article.range.upperBound...] }
            if !MixedUnits.isFormConnector(input[connector]), MixedUnits.isListPrefix(Words.spelling(prefix)) { return nil }
            if prefix.contains("-"), Words.target(Reading.trimmed(prefix))?.machineWord == nil,
               Words.target(Reading.trimmed(prefix))?.id?.isNamedRewrite != true,
               !Words.isPartialForm(prefix) { return nil }
            return .target(source: String(head[...end]), prefix: String(prefix))
        }
        if input.wholeMatch(of: /.*\s(?:to|in|as|into)/.ignoresCase()) != nil { return nil }
        if let match = input.wholeMatch(of: /.*[0-9]\s+([\p{L}°µ0-9²³\/^]*)/) {
            return UnitChoice.choices.contains { $0.symbol == match.1 } ? nil : .unit(String(match.1))
        }
        guard let word = input.firstMatch(of: /(?:^|[^\p{L}\p{N}_.])([\p{L}_][\p{L}\p{N}_]*)$/) else { return nil }
        return .word(String(word.1))
    }

    /// Complete form words are already requests. Partial words can share spelling with a unit.
    var partialForm: Bool {
        guard case .target(_, let prefix) = self else { return false }
        return Words.target(Reading.trimmed(prefix[...])) == nil && Words.isPartialForm(prefix[...])
    }

    var canonicalTarget: Bool {
        let spelling = Words.spelling(prefix[...])
        guard let target = Words.target(spelling[...]) else { return false }
        return target.machineWord != nil || MixedUnits(phrase: spelling)?.phrase == spelling || target.forms.contains { $0.canonical == spelling && $0.id != .base }
    }

    var formAlias: Bool {
        let spelling = Words.spelling(prefix[...])
        return Words.target(spelling[...])?.forms.contains { $0.aliases.contains(spelling) } == true
    }

    private static let percentChange = LibraryEntry("change start end", "percent change", "% change 80→100", name: "percent change")

    /// Find the innermost recognized call at the caret. Nested calls, matrices and quotes own their commas.
    static func hint(in prefix: Substring, preferred: (entry: LibraryEntry, head: String)? = nil) -> ArgumentHint? {
        guard prefix.utf16.count <= Reading.previewLimit else { return nil }
        if let (start, end) = Reading.percentChange(in: String(prefix)), start.isEmpty || end.isEmpty {
            return ArgumentHint(entry: percentChange, index: start.isEmpty ? 0 : 1)
        }
        var stack: [(name: String, index: Int, open: String.Index)] = []
        var name = ""
        for match in prefix.matches(of: #/"(?:[^"\\]|\\.)*(?:"|$)|'(?:[^'\\]|\\.)*(?:'|$)|[\p{L}_]\w*|[^\s]/#) {
            let token = match.0
            switch token {
            case "(": stack.append((name, 0, match.range.upperBound))
            case "[": stack.append(("", 0, match.range.upperBound))
            case ")", "]": if !stack.isEmpty { stack.removeLast() }
            case ",": if let last = stack.indices.last { stack[last].index += 1 }
            default: break
            }
            name = token.first?.isLetter == true ? token.lowercased() : ""
        }
        for call in stack.reversed() {
            if let preferred, call.name == preferred.entry.name, prefix[..<call.open] == preferred.head {
                return ArgumentHint(entry: preferred.entry, index: call.index)
            }
            if call.name == "inv" {
                let operand = Reading.trimmed(prefix[call.open...])
                if operand.isEmpty {
                    return ArgumentHint(entry: LibraryEntry.inverseOverloads[0], index: 0, showOverloads: true)
                }
                if operand.hasPrefix("[") {
                    let entry = LibraryEntry.inverseOverloads[call.index == 0 ? 0 : 1]
                    return ArgumentHint(entry: entry, index: call.index)
                }
            }
            if let entry = LibraryEntry.byName[call.name], entry.shipped, !entry.arguments.isEmpty {
                return ArgumentHint(entry: entry, index: call.index)
            }
        }
        return nil
    }

    func words(in input: String, recent: [RecentEntry], variables: [SessionScope.Definition] = []) -> [Suggestion] {
        guard case .word(let prefix) = self else { return [] }
        let wholePrefix = input.lowercased(), wordPrefix = prefix.lowercased()
        if input != prefix, LibraryEntry.byName[wordPrefix] != nil { return [] }
        let recentMatches = recent.lazy.filter { $0.input != input && $0.input.lowercased().hasPrefix(wholePrefix) }.prefix(2)
        let variableMatches = variables.filter { $0.name != prefix && $0.name.hasPrefix(prefix) }.prefix(2)
        // Keep short prefixes useful across functions. Expand the inverse signatures once the name is identified.
        let entries = wordPrefix == "inv" ? LibraryEntry.inverseCompletions : LibraryEntry.entries
        let library = entries.lazy.filter { entry in
            let matchAliases = ["nCr", "nPr"].contains(entry.name) ||
                entry.name == "norminv" && wordPrefix.count > 3 || entry.name == "corr" && wordPrefix.count >= 3
            return entry.shipped && (entry.name.lowercased().hasPrefix(wordPrefix) ||
                matchAliases && entry.aliases.contains { $0.hasPrefix(wordPrefix) })
                && (entry.name != prefix || !entry.arguments.isEmpty)
        }
        return library.prefix(5 - recentMatches.count - variableMatches.count).map(Suggestion.library)
            + variableMatches.map(Suggestion.variable) + recentMatches.map(Suggestion.recent)
    }

    var unitMatches: [UnitChoice] {
        UnitChoice.choices.filter { $0.symbol.hasPrefix(prefix) }
    }

    func formMatches(for resolution: Resolution) -> [FormWord] {
        let prefix = Words.spelling(prefix[...])
        let order = resolution.completionForms
        let ordinary: [FormWord] = order.compactMap { id in
            guard id != .binaryWidth, let word = Words.byID[id], matches(word, prefix: prefix, kind: resolution.metadata.kind) else { return nil }
            return word
        }
        if resolution.metadata.kind == .integer { return ordinary + Words.machineCompletions(prefix) }
        guard prefix.contains(" "), let family = resolution.mixedUnitFamily, let word = Words.byID[.mixedUnits] else { return ordinary }
        let decompositions = MixedUnits.spellings.compactMap { units, spellings -> FormWord? in
            guard units.family == family, spellings.contains(where: { $0.hasPrefix(prefix) }) else { return nil }
            return FormWord(word.id, word.description, label: word.label, canonical: units.phrase,
                            aliases: spellings, kinds: word.kinds, tier: word.tier)
        }
        return ordinary + decompositions
    }

    func formMatches(kind: ResultKind) -> Bool {
        let prefix = Words.spelling(prefix[...])
        return Words.forms.contains {
            ($0.kinds.isEmpty || $0.kinds.contains(kind)) && matches($0, prefix: prefix, kind: kind)
        }
    }

    func formMatches(_ ids: [FormID], kind: ResultKind) -> Bool {
        let prefix = Words.spelling(prefix[...])
        return ids.contains { id in
            Words.byID[id].map { matches($0, prefix: prefix, kind: kind) } ?? false
        }
    }

    private func matches(_ word: FormWord, prefix: String, kind: ResultKind) -> Bool {
        guard word.shipped, word.id != .base else { return false }
        return word.canonical.hasPrefix(prefix) || word.aliases.contains {
            $0.hasPrefix(prefix) && (!Words.primeFactorAliases.contains($0) || kind == .integer)
        }
    }

    func targets(of resolution: Resolution, using engine: Engine,
                 cached: [String: Answer] = [:]) async -> (rows: [Suggestion], values: [String: Answer]) {
        guard case .target(let source, let prefix) = self, resolution.value != nil else { return ([], [:]) }
        let forms = formMatches(for: resolution)
        guard !canonicalTarget else { return ([], cached) }
        var values = cached
        var units: [Suggestion] = []
        if resolution.sourceHasUnits, let value = resolution.value {
            for unit in unitMatches where !source.hasSuffix(" " + unit.symbol) {
                // Find a complete compatible target even when the display limit is already full.
                if units.count >= max(1, 5 - forms.count), unit.symbol != prefix { continue }
                let answer: Answer
                if let previous = values["unit:\(unit.symbol)"] {
                    answer = previous
                } else {
                    answer = await engine.previewUnit(unit.symbol, of: value, math: resolution.completionMath)
                    guard !Task.isCancelled, !answer.stopped else { return ([], cached) }
                    if !answer.isBusy { values["unit:\(unit.symbol)"] = answer }
                }
                if !answer.isError, !answer.text.isEmpty {
                    if unit.symbol == prefix { return ([], values) }
                    units.append(.unit(unit, answer))
                }
            }
        }
        let resolver = Resolver(engine: engine)
        let count = units.isEmpty ? 5 : min(4, max(forms.count, 1))
        var matches: [Suggestion] = []
        for word in forms.prefix(count) {
            let key = word.completionKey
            let expensive = resolution.selected != word.id && word.id.isAlgebra
            var answer = values[key]
            if answer == nil, !expensive {
                let parameter: FormRequest.Parameter? = switch word.id {
                case .binaryWidth: MachineWord(word.canonical).map(FormRequest.Parameter.machineWord)
                case .mixedUnits: MixedUnits(phrase: word.canonical).map(FormRequest.Parameter.mixedUnits)
                default: nil
                }
                answer = await resolver.completionPreview(FormRequest(word.id, parameter: parameter), of: resolution)
                guard !Task.isCancelled else { return ([], cached) }
                if let answer { values[key] = answer }
            }
            if (word.id == .binaryWidth || word.id == .mixedUnits), answer == nil { continue }
            matches.append(.form(word, answer, expensive: expensive))
        }
        return (matches + units.prefix(5 - matches.count), values)
    }
}

enum Suggestion: Identifiable {
    case library(LibraryEntry)
    case unit(UnitChoice, Answer?)
    case form(FormWord, Answer?, expensive: Bool)
    case variable(SessionScope.Definition)
    case recent(RecentEntry)

    var isRecent: Bool { if case .recent = self { true } else { false } }

    var description: String {
        switch self {
        case .library(let entry): return entry.description
        case .unit(let unit, _): return unit.name
        case .form(let word, _, let expensive):
            return expensive ? "computed when chosen" : word.description
        case .variable(let definition):
            let typed = definition.source.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = typed.wholeMatch(of: /[+−-]?(?:\d+\.\d+|\.\d+)/) != nil ? typed : definition.answer.text
            return "your variable, \(value)"
        case .recent: return ""
        }
    }

    @MainActor var announcement: String {
        if case .recent(let row) = self { return "\(InputSyntax(row.input, logReading: row.logReading, wordSpans: row.wordSpans ?? []).spoken), Recent, \(row.spoken)" }
        if case .variable(let definition) = self { return "\(definition.name), \(description)" }
        if case .unit(let unit, let answer?) = self { return "\(unit.name), \(answer.spoken)" }
        if case .form(_, let answer, _) = self {
            let text = answer.map { BarModel.largeAnswerSummary($0.text, digits: $0.decimalDigitCount) ?? $0.text }
            return [insertion, description, text].compactMap { $0 }.joined(separator: ", ")
        }
        return "\(insertion), \(description)"
    }

    var announcementKey: String {
        if case .form(_, let answer?, _) = self { return id + ":" + answer.text.prefix(64) }
        return id
    }

    var id: String {
        switch self {
        case .library(let entry): "library:\(entry.id)"
        case .unit(let unit, _): "unit:\(unit.symbol)"
        case .form(let word, _, _): word.completionKey
        case .variable(let definition): "variable:\(definition.name)"
        case .recent(let row): row.id.uuidString
        }
    }

    var insertion: String {
        switch self {
        case .library(let entry): entry.template
        case .unit(let unit, _): unit.symbol
        case .form(let word, _, _): word.canonical
        case .variable(let definition): definition.name
        case .recent(let row): row.input
        }
    }

    var preview: Answer? {
        switch self {
        case .unit(_, let answer), .form(_, let answer, _): answer
        default: nil
        }
    }

    func matchesTarget(_ prefix: String) -> Bool {
        switch self {
        case .unit(let unit, _): return unit.symbol.hasPrefix(prefix)
        case .form(let word, _, _):
            let target = Words.spelling(prefix[...])
            return word.canonical.hasPrefix(target) ||
                (word.id == .binaryWidth || word.id == .mixedUnits) && word.aliases.contains { $0.hasPrefix(target) }
        default: return false
        }
    }

    func edit(_ input: String, prefix: String) -> String {
        if case .recent = self { return insertion }
        return input.dropLast(prefix.count) + replacement
    }

    var replacement: String {
        if case .library(let entry) = self, !entry.arguments.isEmpty { return entry.name + "(" }
        return insertion
    }

    func ghost(after prefix: String) -> String {
        switch self {
        case .library(let entry):
            return String(entry.name.dropFirst(prefix.count)) + (entry.arguments.isEmpty ? "" : "(")
        case .unit(let unit, _): return String(unit.symbol.dropFirst(prefix.count))
        case .form(let word, _, _):
            guard word.canonical.hasPrefix(prefix.lowercased()) else { return "" }
            return String(word.canonical.dropFirst(prefix.count))
        case .variable(let definition): return String(definition.name.dropFirst(prefix.count))
        case .recent: return ""
        }
    }
}

private extension FormWord {
    var completionKey: String {
        "form:" + (id == .binaryWidth || id == .mixedUnits ? canonical : id.rawValue)
    }
}
