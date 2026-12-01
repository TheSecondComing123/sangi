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
    ]
}

struct ArgumentHint: Equatable {
    let entry: LibraryEntry
    let index: Int

    var argument: String { entry.arguments[min(index, entry.arguments.count - 1)] }
    var note: String? { index == entry.arguments.count - 1 ? entry.lastArgumentNote : nil }
    var label: String { note.map { "\(argument) \($0)" } ?? "Argument \(index + 1): \(argument)" }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entry.name == rhs.entry.name && lhs.index == rhs.index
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
        if let match = input.wholeMatch(of: /(.*\S)(\s+(?:to|in|as|into)\s+|\s*(?:→|->)\s*)([\p{L}°µ0-9²³\/^]*)/.ignoresCase()),
           let connector = Reading.conversions(in: input).last, match.2.indicesRange.overlaps(connector) {
            return .target(source: String(match.1), prefix: String(match.3))
        }
        if input.wholeMatch(of: /.*\s(?:to|in|as|into)/.ignoresCase()) != nil { return nil }
        if let match = input.wholeMatch(of: /.*[0-9]\s+([\p{L}°µ0-9²³\/^]*)/) {
            return UnitChoice.choices.contains { $0.symbol == match.1 } ? nil : .unit(String(match.1))
        }
        guard let word = input.firstMatch(of: /(?:^|[^\p{L}\p{N}_.])([\p{L}_][\p{L}\p{N}_]*)$/) else { return nil }
        return .word(String(word.1))
    }

    private static let percentChange = LibraryEntry("change start end", "percent change", "% change 80→100", name: "percent change")

    /// Find the innermost recognized call at the caret. Nested calls, matrices and quotes own their commas.
    static func hint(in prefix: Substring) -> ArgumentHint? {
        guard prefix.utf16.count <= Reading.previewLimit else { return nil }
        if let (start, end) = Reading.percentChange(in: String(prefix)), start.isEmpty || end.isEmpty {
            return ArgumentHint(entry: percentChange, index: start.isEmpty ? 0 : 1)
        }
        var stack: [(name: String, index: Int)] = []
        var name = ""
        for match in prefix.matches(of: #/"(?:[^"\\]|\\.)*(?:"|$)|'(?:[^'\\]|\\.)*(?:'|$)|[\p{L}_]\w*|[^\s]/#) {
            let token = match.0
            switch token {
            case "(": stack.append((name, 0))
            case "[": stack.append(("", 0))
            case ")", "]": if !stack.isEmpty { stack.removeLast() }
            case ",": if let last = stack.indices.last { stack[last].index += 1 }
            default: break
            }
            name = token.first?.isLetter == true ? token.lowercased() : ""
        }
        for call in stack.reversed() {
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
        let library = LibraryEntry.entries.lazy.filter {
            ($0.name.lowercased().hasPrefix(wordPrefix) ||
             ["nCr", "nPr"].contains($0.name) && $0.aliases.contains { $0.hasPrefix(wordPrefix) })
                && ($0.name != prefix || !$0.arguments.isEmpty)
        }
        return library.prefix(5 - recentMatches.count - variableMatches.count).map(Suggestion.library)
            + variableMatches.map(Suggestion.variable) + recentMatches.map(Suggestion.recent)
    }

    var unitMatches: [UnitChoice] {
        UnitChoice.choices.filter { $0.symbol.hasPrefix(prefix) }
    }

    func targets(using engine: Engine, math: MathOptions = MathOptions()) async -> [Suggestion] {
        guard case .target(let source, _) = self else { return [] }
        var matches: [Suggestion] = []
        for unit in unitMatches {
            if source.hasSuffix(" " + unit.symbol) { continue }
            let answer = await engine.evaluate("\(source) to \(unit.symbol)", unitPreview: true, math: math)
            if answer.stopped || Task.isCancelled { return [] }
            if !answer.isError, !answer.text.isEmpty {
                matches.append(.unit(unit, answer))
                if matches.count == 5 { break }
            }
        }
        // A finished target should leave the normal answer forms available.
        return matches.contains { $0.insertion == prefix } ? [] : matches
    }
}

enum Suggestion: Identifiable {
    case library(LibraryEntry)
    case unit(UnitChoice, Answer?)
    case variable(SessionScope.Definition)
    case recent(RecentEntry)

    var isRecent: Bool { if case .recent = self { true } else { false } }

    var description: String {
        switch self {
        case .library(let entry): return entry.description
        case .unit(let unit, _): return unit.name
        case .variable(let definition):
            let typed = definition.source.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = typed.wholeMatch(of: /[+−-]?(?:\d+\.\d+|\.\d+)/) != nil ? typed : definition.answer.text
            return "your variable, \(value)"
        case .recent: return ""
        }
    }

    @MainActor var announcement: String {
        if case .recent(let row) = self { return "\(InputSyntax(row.input, logReading: row.logReading).spoken), Recent, \(row.spoken)" }
        if case .variable(let definition) = self { return "\(definition.name), \(description)" }
        if case .unit(let unit, let answer?) = self { return "\(unit.name), \(answer.spoken)" }
        return "\(insertion), \(description)"
    }

    var id: String {
        switch self {
        case .library(let entry): "library:\(entry.name)"
        case .unit(let unit, _): "unit:\(unit.symbol)"
        case .variable(let definition): "variable:\(definition.name)"
        case .recent(let row): row.id.uuidString
        }
    }

    var insertion: String {
        switch self {
        case .library(let entry): entry.template
        case .unit(let unit, _): unit.symbol
        case .variable(let definition): definition.name
        case .recent(let row): row.input
        }
    }

    func edit(_ input: String, prefix: String) -> String {
        if case .recent = self { return insertion }
        let head = input.dropLast(prefix.count)
        if case .library(let entry) = self, !entry.arguments.isEmpty { return head + entry.name + "(" }
        return head + insertion
    }

    func ghost(after prefix: String) -> String {
        switch self {
        case .library(let entry):
            return String(entry.name.dropFirst(prefix.count)) + (entry.arguments.isEmpty ? "" : "(")
        case .unit(let unit, _): return String(unit.symbol.dropFirst(prefix.count))
        case .variable(let definition): return String(definition.name.dropFirst(prefix.count))
        case .recent: return ""
        }
    }
}
