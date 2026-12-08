import SwiftUI

/// A presentation pass over the original spelling. Incomplete or unfamiliar syntax stays literal.
struct InputMath: View {
    let source: String
    var size: CGFloat = Theme.inputSize
    var logReading: String?
    var variables: Set<String> = []
    var wave: NSRange?
    var waveVisible = true
    var compact = false
    /// Fractions on the line, as a reading spells its grouping: 1/(2x), not a built-up fraction.
    var linear = false
    var caretIsXOR = false
    var wordSpans: [Reading.WordSpan] = []

    var body: some View {
        let syntax = makeSyntax(source)
        HStack(alignment: compact ? .center : .firstTextBaseline, spacing: 0) {
            if let wave, let range = Range(wave, in: source) {
                render(makeSyntax(String(source[..<range.lowerBound]),
                                  spans: wordSpans.filter { NSMaxRange($0.range) <= wave.location }))
                Text(source[range])
                    .font(Theme.math(size))
                    .foregroundStyle(Theme.ink)
                    .overlay(alignment: Alignment(horizontal: .leading, vertical: .firstTextBaseline)) {
                        Wave().stroke(Theme.red, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .frame(height: 4)
                            .opacity(waveVisible ? 1 : 0)
                            .alignmentGuide(.firstTextBaseline) { $0[.top] - 4 }
                    }
                render(makeSyntax(String(source[range.upperBound...]), spans: wordSpans.compactMap { span in
                    guard span.range.location >= NSMaxRange(wave) else { return nil }
                    var shifted = span
                    shifted.range.location -= NSMaxRange(wave)
                    return shifted
                }))
            } else {
                render(syntax)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel { _ in SpokenLabel { syntax.spoken } }
    }

    private func makeSyntax(_ text: String, spans: [Reading.WordSpan]? = nil) -> InputSyntax {
        InputSyntax(text, logReading: logReading, variables: variables, caretIsXOR: caretIsXOR, wordSpans: spans ?? wordSpans)
    }

    private func render(_ syntax: InputSyntax) -> some View {
        MathView(node: .multiply(syntax.nodes), size: size, inlineFractions: compact, linearFractions: linear,
                 inputLayout: true, baselineLayout: !compact)
    }

    private struct Wave: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: 0, y: rect.midY))
            for x in stride(from: CGFloat.zero, to: rect.width, by: 8) {
                let width = min(8, rect.width - x)
                path.addQuadCurve(to: CGPoint(x: x + width / 2, y: rect.midY),
                                  control: CGPoint(x: x + width / 4, y: rect.midY - rect.height))
                path.addQuadCurve(to: CGPoint(x: x + width, y: rect.midY),
                                  control: CGPoint(x: x + 3 * width / 4, y: rect.midY + rect.height))
            }
            return path
        }
    }
}

/// SwiftUI builds the text when it resolves the accessibility label.
struct SpokenLabel: View {
    let speech: () -> String

    var body: some View { Text(verbatim: speech()) }
}

@MainActor struct InputSyntax {
    private static let readingUnits = Set(UnitChoice.choices.map(\.symbol))

    static func accessibilityReading(_ source: String, spans: [Reading.WordSpan], logReading: String?, isQuantity: Bool,
                                     variables: Set<String> = [], caretIsXOR: Bool = false) -> String? {
        guard source.utf16.count <= Reading.previewLimit else { return nil }
        // Where an implicit product binds tighter than it reads (1/2x, e^iπ), say the grouping the engine uses.
        if source.contains(/\/\s*\d+(?:\.\d+)?\p{L}|\^\s*[−+-]?(?:i|e|π|pi)(?:i|π|pi)\b/) {
            return InputSyntax(source, logReading: logReading, variables: variables, caretIsXOR: caretIsXOR, wordSpans: spans).spoken
        }
        let fillers = spans.filter { $0.kind == .filler }
        let mayReadInches = source.contains("in")
        let mayReadRepetend = Reading.mayContainRepetend(source) || source.contains { "．٫）".contains($0) }
        guard !fillers.isEmpty || logReading != nil || mayReadInches || mayReadRepetend else { return nil }
        var reading = source
        var edits = fillers.map { ($0.range, "") }
        if !fillers.isEmpty {
            let cuts = Reading.conversions(in: source)
            for (index, cut) in cuts.enumerated() where source[cut].lowercased() == "to" {
                let end = index + 1 < cuts.count ? cuts[index + 1].lowerBound : source.endIndex
                let target = Reading.trimmed(source[cut.upperBound..<end])
                if let form = Words.target(target), !form.nativeUnit {
                    edits.append((NSRange(cut, in: source), "as"))
                }
            }
            for (range, replacement) in edits.sorted(by: { $0.0.location > $1.0.location }) {
                if let range = Range(range, in: reading) { reading.replaceSubrange(range, with: replacement) }
            }
            reading = String(Reading.trimmed(reading[...]))
        }
        if let logReading {
            let original = reading
            reading = original.replacing(Reading.token) { match in
                guard match.0.lowercased() == "log" else { return String(match.0) }
                let tail = original[match.range.upperBound...].drop(while: \.isWhitespace)
                return Reading.isCommonLog(tail) ? logReading : String(match.0)
            }
        }
        if mayReadInches {
            let original = reading
            let connectors = Reading.solveAwareConversions(in: original, body: original[...])
            let tokens = original.matches(of: Reading.token).filter { !$0.0.allSatisfy(\.isWhitespace) }
            var context = Reading.UnitContext()
            var inches: Set<Range<String.Index>> = []
            for (index, token) in tokens.enumerated() {
                let unit = context.consume(tokens, at: index, contextual: false) { readingUnits.contains($0) ? 1 : 0 }
                guard token.0 == "in", !connectors.contains(token.range), index > 0 else { continue }
                let previous = tokens[index - 1]
                if unit || isQuantity && (connectors.contains(previous.range) ||
                    previous.0 == ")" && previous.range.upperBound < token.range.lowerBound) {
                    inches.insert(token.range)
                }
            }
            reading = original.replacing(Reading.token) { match in
                inches.contains(match.range) ? "inches" : String(match.0)
            }
        }
        if mayReadRepetend {
            let display = Reading.numbers(Reading.normalizedCharacters(reading), display: true).0
            let spoken = display.replacing(Reading.token) { match in
                guard let (head, period) = Reading.repetendParts(match.0) else { return String(match.0) }
                return MathNode.number("\(head)¯\(period)").spoken
            }
            if spoken != display { reading = spoken }
        }
        return reading == source ? nil : reading
    }

    let nodes: [MathNode]
    let hasRepetend: Bool
    var spoken: String {
        MathNode.spokenProduct(nodes, written: true)
            .replacingOccurrences(of: "times open parenthesis", with: "times the quantity")
    }
    private let normalized: Bool
    var hasFormatting: Bool { normalized || nodes.contains(where: Self.isFormatted) }

    private static func isFormatted(_ node: MathNode) -> Bool {
        switch node {
        case .function, .divide, .power, .vector, .formWord, .filler, .temporal: true
        case .number(let text): text.contains("¯") || text.firstMatch(of: /[eE][+−-]?\d+$/) != nil || MathView.grouped(text) != text
        case .variable(let name): MathView.mathItalic(name) != name
        case .text(let text): binary.values.contains(text)
        case .multiply(let items), .parens(.multiply(let items)): items.contains(where: isFormatted)
        default: false
        }
    }

    // Text nodes with these values use the renderer's binary-operator spacing.
    private static let binary = [
        "+": " + ", "-": " − ", "−": " − ", "*": " · ", "×": " · ", "✕": " × ", "⋅": " · ", "mod": " mod ", "to": " to ",
        "=": " = ", "⊕": " ⊕ ", "xor": " xor "
    ]

    init(_ source: String, logReading: String? = nil, variables: Set<String> = [], caretIsXOR: Bool = false,
         wordSpans: [Reading.WordSpan] = []) {
        guard source.utf16.count <= Reading.previewLimit else {
            nodes = [.text(source)]
            hasRepetend = false
            normalized = false
            return
        }
        let read = Reading.numbers(Reading.normalizedCharacters(source), display: true).0
        func tokenize(_ text: Substring, with symbols: [String.Index: MathNode]) -> Parser {
            let matches = text.matches(of: Reading.token)
            let tokens = matches.map { caretIsXOR && $0.0 == "^" ? "xor" : String($0.0) }
            let annotations = Dictionary(uniqueKeysWithValues: matches.enumerated().compactMap { index, match in
                symbols[match.range.lowerBound].map { (index, $0) }
            })
            return Parser(tokens: tokens, logReading: logReading, variables: variables, annotations: annotations)
        }
        func calculus(_ math: Substring, symbols: [String.Index: MathNode] = [:]) -> [MathNode]? {
            func parse(_ text: Substring) -> MathNode {
                let parser = tokenize(text, with: symbols)
                return .multiply(parser.sequence(parser.tokens.indices))
            }
            if let derivative = math.wholeMatch(of: Reading.derivative)?.output, let operand = derivative.4 {
                let (_, superscript, ordinaryVariable, partialVariable, _, evaluationPoint) = derivative
                let symbol = partialVariable == nil ? "d" : "∂"
                let variable = String(ordinaryVariable ?? partialVariable ?? "x")
                let order = String(superscript ?? "")
                let numerator = MathNode.function(symbol, [])
                let denominator = MathNode.multiply([.function(symbol, []), .variable(variable)])
                let ratio = order.isEmpty ? MathNode.divide(numerator, denominator) : .divide(
                    .multiply([numerator, .text(order)]), .multiply([denominator, .text(order)]))
                var expression: [MathNode] = [ratio, .text(" "), parse(operand)]
                if let at = evaluationPoint { expression += [.text(" at "), parse(at)] }
                return expression
            } else if let integral = math.wholeMatch(of: Reading.integralBounds) {
                let (integrand, variable) = Reading.differential(integral.3)
                let inferred = variable.isEmpty ? Reading.freeCalculusSymbols(in: String(integrand),
                    isFunction: { LibraryEntry.byName[$0.lowercased()] != nil },
                    valueKind: { name in UnitChoice.choices.contains { $0.symbol == name } ? 1 : 0 })
                    .subtracting(variables) : []
                let differential = variable.isEmpty ? (inferred.count == 1 ? inferred.first : nil) : String(variable)
                var arguments = [parse(integral.1), parse(integral.2), parse(integrand)]
                if let differential { arguments.append(.variable(differential)) }
                return [.function("∫", arguments)]
            } else if let integral = math.wholeMatch(of: Reading.antiderivative) {
                return [.function("∫", [parse(integral.1), .variable(String(integral.2))])]
            }
            return nil
        }
        if !wordSpans.isEmpty {
            var words: [String] = []
            var annotations: [Int: MathNode] = [:]
            var start = source.startIndex
            let symbols = Dictionary(wordSpans.compactMap { span -> (String.Index, Reading.WordSpan.Kind)? in
                guard span.kind == .symbol || span.kind == .authoredUnit, let range = Range(span.range, in: source)
                else { return nil }
                return (range.lowerBound, span.kind)
            }, uniquingKeysWith: { first, _ in first })
            func append(_ parser: Parser) {
                for (index, node) in parser.annotations { annotations[words.count + index] = node }
                words += parser.tokens
            }
            func appendMath(_ math: Substring) {
                let display = Reading.numbers(Reading.normalizedCharacters(String(math)), display: true).0
                var displaySymbols: [String.Index: MathNode] = [:]
                if !symbols.isEmpty {
                    // Formatting numbers can change offsets but preserves the
                    // identifier sequence within this math segment.
                    let names = math.matches(of: Reading.token).filter { $0.0.wholeMatch(of: Reading.name) != nil }
                    let normalized = display.matches(of: Reading.token).filter { $0.0.wholeMatch(of: Reading.name) != nil }
                    for (original, token) in zip(names, normalized) {
                        guard original.0 == token.0, let kind = symbols[original.range.lowerBound] else { continue }
                        displaySymbols[token.range.lowerBound] = kind == .symbol ? .variable(String(token.0)) : .unit(String(token.0))
                    }
                }
                let head = Reading.trimmed(display[...])
                if head.prefixMatch(of: /(?:d[¹²³⁴⁵⁶⁷⁸⁹]*\/d|∂\/∂|∫|int\b|integral\b|integrate\b)/.ignoresCase()) != nil {
                    let cut = Reading.conversions(in: display).first?.lowerBound ?? display.endIndex
                    let operand = Reading.trimmed(display[..<cut])
                    if let structure = calculus(operand, symbols: displaySymbols) {
                        append(tokenize(display[..<operand.startIndex], with: displaySymbols))
                        annotations[words.count] = .multiply(structure)
                        words.append(String(operand))
                        append(tokenize(display[operand.endIndex...], with: displaySymbols))
                        return
                    }
                }
                append(tokenize(display[...], with: displaySymbols))
            }
            for span in wordSpans.sorted(by: { $0.range.location < $1.range.location }) {
                guard span.kind != .symbol, span.kind != .authoredUnit,
                      let range = Range(span.range, in: source), range.lowerBound >= start else { continue }
                appendMath(source[start..<range.lowerBound])
                let word = String(source[range])
                annotations[words.count] = switch span.kind {
                case .formWord: .formWord(word)
                case .filler: .filler(word)
                case .temporal: .temporal(word, CivilDate(iso: word[...])?.spoken ?? FixedInstant.speech(word))
                case .symbol, .authoredUnit: nil
                }
                words.append(word)
                start = range.upperBound
            }
            appendMath(source[start...])
            nodes = Parser(tokens: words, logReading: logReading, variables: variables, annotations: annotations).sequence(words.indices)
        } else if let structure = calculus(read[...]) {
            nodes = structure
        } else {
            let parser = tokenize(read[...], with: [:])
            nodes = parser.sequence(parser.tokens.indices)
        }
        hasRepetend = Reading.mayContainRepetend(read) && read.matches(of: Reading.token).contains {
            Reading.repetendParts($0.0) != nil
        }
        normalized = source != read
    }

    @MainActor private struct Parser {
        let tokens: [String]
        let logReading: String?
        let variables: Set<String>
        var annotations: [Int: MathNode] = [:]

        private static let units = Set(UnitChoice.choices.map(\.symbol))
        private static let commands: Set<String> = ["mod", "diff", "int", "integrate", "factorize", "factorise", "simplify", "solve", "choose", "binomial", "comb", "avg", "average", "√", "∫", "plot", "cbrt", "limit", "sum"]

        func sequence(_ range: Range<Int>, depth: Int = 0) -> [MathNode] {
            guard depth < 24 else { return [.text(tokens[range].joined())] }
            var index = range.lowerBound
            var nodes: [MathNode] = []
            while index < range.upperBound {
                let start = index
                if let op = InputSyntax.binary[tokens[start].lowercased()],
                          let left = (range.lowerBound..<start).last(where: { !tokens[$0].allSatisfy(\.isWhitespace) }),
                          let right = next(start + 1, range.upperBound),
                          tokens[left].last.map({ $0.isLetter || $0.isNumber || ")]!%".contains($0) }) == true,
                          tokens[right].first.map({ $0.isLetter || $0.isNumber || "([√.".contains($0) }) == true {
                    if case .text(let spaces)? = nodes.last, spaces.allSatisfy(\.isWhitespace) { nodes.removeLast() }
                    nodes.append(.text(op))
                    index = right
                } else if let node = operand(&index, end: range.upperBound, depth: depth) {
                    nodes.append(node)
                } else {
                    nodes.append(.text(tokens[index]))
                    index += 1
                }
            }
            return nodes
        }

        private func operand(_ index: inout Int, end: Int, depth: Int) -> MathNode? {
            // A whole number then a space makes a mixed number: 3 1/2x is 3½ times x, so the 2 stays alone.
            let mixed = index > 0 && tokens[index - 1].allSatisfy(\.isWhitespace)
                && tokens[..<index].last(where: { !$0.allSatisfy(\.isWhitespace) })?.allSatisfy(\.isNumber) == true
            guard var node = power(&index, end: end, depth: depth) else { return nil }
            while let slash = next(index, end), ["/", "∕"].contains(tokens[slash]),
                  let start = next(slash + 1, end) {
                var rhs = start
                guard var denominator = power(&rhs, end: end, depth: depth) else { break }
                // An implicit product binds before the division, as libqalculate reads it: 1/2x is 1/(2x).
                var factors = [denominator]
                while !mixed, isAdjacentOperand(at: rhs, end: end), let factor = power(&rhs, end: end, depth: depth) {
                    factors.append(factor)
                }
                if factors.count > 1 { denominator = .multiply(factors) }
                guard !hasOperators(after: rhs, end: end), !isAdjacentOperand(at: rhs, end: end) else { break }
                switch (node, denominator) {
                case (.unit, .unit):
                    index = rhs
                    return .divide(node, denominator)
                case (.unit, _), (_, .unit): return node
                default: node = .divide(node, denominator)
                }
                index = rhs
            }
            return node
        }

        private func power(_ index: inout Int, end: Int, depth: Int) -> MathNode? {
            guard depth < 24, let base = atom(&index, end: end, depth: depth) else { return nil }
            guard let marker = next(index, end), ["^", "**"].contains(tokens[marker]),
                  var rhs = next(marker + 1, end) else { return base }
            let negative = ["-", "−"].contains(tokens[rhs])
            if negative {
                guard let start = next(rhs + 1, end) else { return base }
                rhs = start
            }
            guard let exponent = power(&rhs, end: end, depth: depth + 1),
                  !hasOperators(after: rhs, end: end) else { return base }
            index = rhs
            // libqalculate reads e^iπ as (e^i)π, and e^iπ^2 as (e^i)(π^2): only the first constant is the exponent.
            var (inner, outer): (MathNode, MathNode?) = (exponent, nil)
            if case .power(let b, let e) = exponent { (inner, outer) = (b, e) }
            if case .variable(let name) = inner, !variables.contains(name),
               let split = name.wholeMatch(of: /(i|e|π|pi)(i|π|pi)/) {
                let first = MathNode.variable(String(split.1)), second = MathNode.variable(String(split.2))
                return .multiply([.power(base, negative ? .negate(first) : first), outer.map { .power(second, $0) } ?? second])
            }
            return .power(base, negative ? .negate(exponent) : exponent)
        }

        private func atom(_ index: inout Int, end: Int, depth: Int) -> MathNode? {
            if let annotation = annotations[index] {
                index += 1
                return annotation
            }
            let text = tokens[index], name = text.lowercased()
            if text == "°", let suffix = next(index + 1, end), ["C", "F"].contains(tokens[suffix]) {
                index = suffix + 1
                return .unit(text + tokens[suffix])
            }
            if text == "(", let close = closing(index, end) {
                let content = sequence((index + 1)..<close, depth: depth + 1)
                index = close + 1
                return .parens(.multiply(content))
            }
            if text == "[", let close = closing(index, end),
               let rows = matrix((index + 1)..<close, depth: depth + 1) {
                index = close + 1
                return .vector(rows)
            }
            if text.first?.isNumber == true || text.first == "." && text.count > 1 {
                index += 1
                if let (head, period) = Reading.repetendParts(text[...]) { return .number("\(head)¯\(period)") }
                if text.wholeMatch(of: Radix.literal) != nil { return .text(text) }
                return .number(text)
            }
            guard text.wholeMatch(of: Reading.name) != nil || Self.commands.contains(name) else { return nil }
            index += 1
            if let previous = tokens[..<(index - 1)].lastIndex(where: { !$0.allSatisfy(\.isWhitespace) }) {
                let token = tokens[previous]
                if ["to", "in", "as", "into", "→", "->"].contains(token.lowercased())
                    || ["C", "F"].contains(text) && (token == "°"
                        || token.first?.isNumber == true && (previous < index - 2 || !variables.contains(text))) {
                    return .unit(text)
                }
            }
            let entry = LibraryEntry.byName[name]
            let isFunction = entry.map { !$0.arguments.isEmpty } == true || Self.commands.contains(name)
            if isFunction, let open = next(index, end), tokens[open] == "(", let close = closing(open, end) {
                let arguments = arguments(open + 1, close, depth + 1).map { argument in
                    // Date positions accept integer fields, so a bare letter
                    // there is a symbol even when the date reader rejects it.
                    guard name == "date" else { return argument }
                    let cell = if case .multiply(let items) = argument, items.count == 1 { items[0] } else { argument }
                    if case .unit(let value) = cell, value.count == 1 { return MathNode.variable(value) }
                    return argument
                }
                let solvePhrase = name == "solve" && index < open && depth == 0 &&
                    next(close + 1, end).map { !Words.connectors.contains(tokens[$0].lowercased()) } == true
                if !arguments.isEmpty, !solvePhrase {
                    index = close + 1
                    let displayName = name == "log" && arguments.count == 1 ? logReading ?? text : text
                    return .function(name == "sqrt" ? "sqrt" : displayName, arguments)
                }
            }
            if variables.contains(text) { return .variable(text) }
            if isFunction { return .function(name == "log" ? logReading ?? text : text, []) }
            if Self.units.contains(text) || ["to", "in", "as", "into"].contains(name) { return .unit(text) }
            return .variable(text)
        }

        private func next(_ index: Int, _ end: Int) -> Int? {
            (index..<end).first { !tokens[$0].allSatisfy(\.isWhitespace) }
        }

        // Preserve the source where a postfix operator or implicit product could change grouping.
        private func hasOperators(after index: Int, end: Int) -> Bool {
            next(index, end).map { ["!", "%", "°", "^", "**"].contains(tokens[$0]) } ?? false
        }

        private func isAdjacentOperand(at index: Int, end: Int) -> Bool {
            guard index < end, let first = tokens[index].first else { return false }
            return first.isLetter || first.isNumber || "([√".contains(first)
        }

        private func closing(_ start: Int, _ end: Int) -> Int? {
            var depth = 0
            for i in start..<end {
                if ["(", "[", "{"].contains(tokens[i]) { depth += 1 }
                if [")", "]", "}"].contains(tokens[i]) { depth -= 1 }
                if depth == 0 { return tokens[i] == (tokens[start] == "[" ? "]" : ")") ? i : nil }
            }
            return nil
        }

        private func matrix(_ range: Range<Int>, depth: Int) -> [MathNode]? {
            let contents = tokens[range].joined()
            var cellAnnotations: [String.Index: MathNode] = [:]
            var position = contents.startIndex
            for index in range {
                if let annotation = annotations[index] { cellAnnotations[position] = annotation }
                position = contents.index(position, offsetBy: tokens[index].count)
            }
            var rows: [MathNode] = []
            let nested = Reading.split(contents[...], on: ",")
            let slices = nested.count > 1 && nested.allSatisfy({ $0.first == "[" && $0.last == "]" })
                ? nested.map { $0.dropFirst().dropLast() } : Reading.split(contents[...], on: ";")
            var width = 0
            for row in slices {
                let commas = Reading.split(row, on: ",")
                let cells = commas.count > 1 ? commas
                    : row.split(whereSeparator: \.isWhitespace)
                guard !cells.isEmpty, cells.allSatisfy({ !$0.isEmpty }), width == 0 || width == cells.count
                else { return nil }
                width = cells.count
                rows.append(.vector(cells.map {
                    let matches = $0.matches(of: Reading.token)
                    let tokens = matches.map { String($0.0) }
                    let annotations = Dictionary(uniqueKeysWithValues: matches.enumerated().compactMap { index, match in
                        cellAnnotations[match.range.lowerBound].map { (index, $0) }
                    })
                    return .multiply(Parser(tokens: tokens, logReading: logReading, variables: variables,
                                            annotations: annotations).sequence(tokens.indices, depth: depth))
                }))
            }
            return rows
        }

        private func arguments(_ start: Int, _ end: Int, _ depth: Int) -> [MathNode] {
            guard next(start, end) != nil else { return [] }
            var args: [MathNode] = [], head = start, nesting = 0
            for i in start..<end {
                switch tokens[i] {
                case "(", "[", "{": nesting += 1
                case ")", "]", "}": nesting -= 1
                case "," where nesting == 0, ";" where nesting == 0:
                    args.append(.multiply(sequence(head..<i, depth: depth)))
                    head = i + 1
                default: break
                }
            }
            args.append(.multiply(sequence(head..<end, depth: depth)))
            return args
        }
    }
}
