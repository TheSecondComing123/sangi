import Foundation

enum MixedUnits: Int, Codable, Sendable {
    case feetInches = 1, hoursMinutes, hoursMinutesSeconds, poundsOunces

    static let spellings: [(Self, [String])] = [
        (.feetInches, ["ft and in", "feet and inches"]),
        (.hoursMinutes, ["h and min", "hours and minutes"]),
        (.hoursMinutesSeconds, ["h min s", "hours minutes seconds", "h and min and s", "hours and minutes and seconds"]),
        (.poundsOunces, ["lb and oz", "pounds and ounces"]),
    ]

    var phrase: String { Self.spellings.first { $0.0 == self }!.1[0] }

    var family: Self { self == .hoursMinutes ? .hoursMinutesSeconds : self }

    static func isFormConnector(_ connector: Substring) -> Bool {
        ["as", "in", ","].contains(connector.lowercased())
    }

    static func isListPrefix(_ phrase: String) -> Bool {
        phrase.contains(" ") && spellings.contains { _, aliases in aliases.contains { $0.hasPrefix(phrase) } }
    }

    init?(phrase: String) {
        guard let match = Self.spellings.first(where: { $0.1.contains(phrase) }) else { return nil }
        self = match.0
    }
}

struct FormWord: Sendable {
    enum Tier: Sendable { case v11, v12, later }

    let id: FormID
    let label: String
    let canonical: String
    let aliases: [String]
    let kinds: Set<ResultKind>
    let tier: Tier
    let shipped: Bool
    let description: String

    init(_ id: FormID, _ description: String, label: String? = nil, canonical: String? = nil,
         aliases: [String] = [], kinds: Set<ResultKind> = [], tier: Tier = .v11, shipped: Bool = true) {
        self.id = id
        self.label = label ?? id.rawValue.prefix(1).uppercased() + id.rawValue.dropFirst()
        self.canonical = canonical ?? id.rawValue.replacingOccurrences(of: "-", with: " ")
        self.aliases = aliases
        self.kinds = kinds
        self.tier = tier
        self.shipped = shipped
        self.description = description
    }
}

enum Words {
    static let limitDirections = ["left": "-1", "right": "1"]

    static func limitDirection(_ spelling: String) -> String? {
        switch spelling {
        case "-", "−": "-1"
        case "+": "1"
        default: limitDirections[spelling]
        }
    }
    static let connectors: Set<String> = ["as", "in", "to", "into", "->", "→"]
    static let arrows: Set<String> = ["->", "→"]
    static let polynomialProducerVariables = ["charpoly": "λ", "interpolate": "x"]
    static var leadingFiller: Regex<(Substring, Substring)> { /\s*(what\s+is|find|compute|express|write|convert|show)\s+/.ignoresCase() }
    static var article: Regex<Substring> { /(?:a|an|the)\s+/.ignoresCase() }
    static var trailingFiller: Regex<(Substring, Substring)> { /\s+(form|notation|number)$/.ignoresCase() }
    static var divisorPhrase: Regex<(Substring, Substring, Substring)> {
        /((?:prime\s+)?factors|prime\s+factori[sz]ation|primes)\s+of\s+(.+)/.ignoresCase()
    }
    static var primeBoundPhrase: Regex<(Substring, Substring, Substring)> { /prime\s+(after|before)\s+(.+)/.ignoresCase() }
    static var primalityQuestion: Regex<(Substring, Substring)> { /is\s+(.+?)\s+prime\??/.ignoresCase() }
    static var squareQuestion: Regex<(Substring, Substring)> { /is\s+(.+?)\s+(?:a\s+)?perfect\s+square\??/.ignoresCase() }
    static var integerRootPhrase: Regex<(Substring, Substring)> { /integer\s+square\s+root\s+of\s+(.+)/.ignoresCase() }
    static var nthPrimePhrase: Regex<(Substring, Substring)> { /nth\s+prime\s+(.+)/.ignoresCase() }
    static var distancePrefix: Regex<Substring> { /\s*distance\s+from\s+/.ignoresCase() }
    static var solveSubjectPrefix: Regex<(Substring, Substring)> {
        /(?:isolate\s+([\p{L}_][\p{L}\p{Nd}_]*)\s+(?:in|from)\s+)/.ignoresCase()
    }
    static var makeSubjectPrefix: Regex<(Substring, Substring)> {
        /make\s+([\p{L}_][\p{L}\p{Nd}_]*)\s+the\s+subject\s+of\s+/.ignoresCase()
    }
    static var termsSubjectPrefix: Regex<(Substring, Substring)> {
        /([\p{L}_][\p{L}\p{Nd}_]*)\s+in\s+terms\s+of\s+[\p{L}_][\p{L}\p{Nd}_]*\s+(?:in|from)\s+/.ignoresCase()
    }
    static var solveTerms: Regex<Substring> {
        /\s+in\s+terms\s+of\s+[\p{L}_][\p{L}\p{Nd}_]*\s*$/.ignoresCase()
    }
    static var bracketedSolve: Regex<(Substring, Substring, Substring, Substring?)> {
        /solve\s+(.+?)\s+on\s*\[(.*)\](?:\s+for\s+([\p{L}_][\p{L}\p{Nd}_]*))?/.ignoresCase()
    }
    static var equationField: Regex<(Substring, Substring)> {
        /\s+over\s+(ℤ|ℚ|ℝ|ℂ|[ZQRC]|integers|rationals|reals|complex)$/.ignoresCase()
    }

    static func subjectPrefix(in source: Substring) -> Regex<(Substring, Substring)>.Match? {
        source.prefixMatch(of: makeSubjectPrefix) ?? source.prefixMatch(of: solveSubjectPrefix)
            ?? source.prefixMatch(of: termsSubjectPrefix)
    }

    static let primeFactorAliases: Set<String> = ["prime", "primes", "prime factors", "prime factorization",
                                                   "prime factorisation", "product of primes"]
    static let participles: Set<String> = [
        "factored", "expanded", "simplified", "combined", "reduced", "rationalized", "rationalised", "rounded", "decomposed", "denested",
    ]
    struct Verb: Sendable {
        let spelling: String
        var tier: FormWord.Tier = .v11
    }

    static let verbs: [Verb] = [
        .init(spelling: "factorize"), .init(spelling: "factorise"), .init(spelling: "factors"), .init(spelling: "factor"),
        .init(spelling: "expand"), .init(spelling: "solve"), .init(spelling: "rearrange"), .init(spelling: "simplify"), .init(spelling: "simplest"),
        .init(spelling: "together"),
        .init(spelling: "cancel"), .init(spelling: "apart"), .init(spelling: "partial fractions"),
        .init(spelling: "complete the square", tier: .v12), .init(spelling: "long division", tier: .v12),
        .init(spelling: "rationalize"), .init(spelling: "rationalise"), .init(spelling: "zeros"), .init(spelling: "roots"),
        .init(spelling: "evaluate"), .init(spelling: "eval"), .init(spelling: "calculate"), .init(spelling: "calc"),
        .init(spelling: "condense", tier: .v12),
        .init(spelling: "denest", tier: .v12),
        .init(spelling: "combine logs", tier: .v12),
        .init(spelling: "expand logs", tier: .v12),
        .init(spelling: "split logs", tier: .v12),
        .init(spelling: "reduce powers", tier: .v12),
        .init(spelling: "product to sum", tier: .v12),
    ]

    private static let verbsBySpelling = Dictionary(uniqueKeysWithValues: verbs.map { ($0.spelling, $0) })

    static func leadingVerb(in source: String) -> Substring? {
        guard let word = source.prefixMatch(of: /(?:(?:complete\s+the\s+square|long\s+division|partial\s+fractions|(?:combine|expand|split)\s+logs|reduce\s+powers|product\s+to\s+sum)\b|[A-Za-z]+)/.ignoresCase())?.0 else { return nil }
        let key = spelling(word)
        guard let verb = verbsBySpelling[key], verb.tier != .later else { return nil }
        if key == "complete the square", byID[.vertex]?.shipped != true { return nil }
        if key == "long division", byID[.longDivision]?.shipped != true { return nil }
        return word
    }

    enum PrecisionTarget {
        case valid(FormRequest.Parameter), invalid(String)
    }

    static func precision(_ text: Substring, defaultPlaces: Int) -> PrecisionTarget? {
        guard text.prefix(65).utf8.count <= 64 else { return nil }
        let limit = FormRequest.Parameter.precisionLimit
        let phrase = spelling(text)
        if phrase == "rounded" { return .valid(.places(defaultPlaces)) }
        if let step = phrase.wholeMatch(of: /nearest(?: (.*))?/) {
            let literal = String(step.1 ?? "").replacing("−", with: "-")
            return positiveStep(literal) ? .valid(.nearest(literal)) : .invalid("Nearest needs a positive finite number")
        }
        guard let match = phrase.wholeMatch(of: /([^ ]+) (dp|decimal places?|places|decimals|sf|sig figs?|significant figures?|significant digits|digits)/) else { return nil }
        let places = ["dp", "decimal place", "decimal places", "places", "decimals"].contains(match.2)
        let minimum = places ? 0 : 1
        guard let count = Int(match.1.replacing("−", with: "-")), (minimum...limit).contains(count) else {
            return .invalid("\(places ? "Decimal places" : "Significant figures") must be a whole number from \(minimum) to \(limit)")
        }
        return .valid(places ? .places(count) : .significantFigures(count))
    }

    static func positiveStep(_ literal: String) -> Bool {
        guard literal.utf8.count <= 64,
              let step = literal.wholeMatch(of: #/\+?([0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:e([+-]?[0-9]+)|/([0-9]+))?/#.ignoresCase()),
              step.1.contains(where: { "123456789".contains($0) }) else { return false }
        if let denominator = step.3 { return denominator.contains(where: { $0 != "0" }) }
        if let exponent = step.2, let power = Int(exponent) { return (-1000...1000).contains(power) }
        return step.2 == nil
    }

    private static let rational: Set<ResultKind> = [.integer, .rational]
    private static let real: Set<ResultKind> = [.integer, .rational, .exactReal]
    private static let algebra: Set<ResultKind> = [.polynomial, .rationalExpression]
    private static let complex: Set<ResultKind> = [.complex]
    private static let angle: Set<ResultKind> = [.angle]
    private static let quantity: Set<ResultKind> = [.quantity]

    static let forms: [FormWord] = [
        .init(.exact, "unrounded value"),
        .init(.fraction, "ratio of whole numbers", aliases: ["frac", "fractions", "improper", "ratio"], kinds: rational),
        .init(.mixed, "whole number and fraction", aliases: ["mixed fraction", "mixed fractions", "mixed numbers", "mixed numeral"], kinds: [.rational]),
        .init(.continuedFraction, "successive integer quotients", label: "Continued fraction",
              canonical: "continued fraction", aliases: ["cf"], kinds: real, tier: .v12),
        .init(.decimal, "decimal digits", aliases: ["dec", "decimals", "decimal point", "approx", "numeric", "≈"]),
        .init(.percent, "value per hundred", aliases: ["%", "percentage", "pct"], kinds: real),
        .init(.scientific, "coefficient times a power of ten", aliases: ["sci", "standard form", "exponential", "e notation"], kinds: real),
        .init(.engineering, "power of ten in multiples of three", aliases: ["eng"], kinds: real),
        .init(.hex, "hexadecimal, base 16", aliases: ["hexadecimal"], kinds: rational),
        .init(.binary, "binary, base 2", aliases: ["bin"], kinds: rational),
        .init(.octal, "octal, base 8", aliases: ["oct"], kinds: rational),
        .init(.base, "digits in another radix", kinds: rational.union(quantity)),
        .init(.binaryWidth, "binary with fixed width and signedness", label: "Binary (8-bit)",
              canonical: "8-bit binary", kinds: [.integer], tier: .v12),
        .init(.roman, "roman numerals", kinds: [.integer]),
        .init(.factored, "product of factors", aliases: ["factor", "factors", "factorization", "factorisation",
              "factorized", "factorised"] + primeFactorAliases.sorted(),
              kinds: algebra.union([.integer, .closedSum])),
        .init(.expanded, "multiply out an expression", aliases: ["expand", "expansion", "standard form"], kinds: algebra.union([.closedSum])),
        .init(.expandedTrig, "expand sums or multiples of angles", label: "Trig expanded", canonical: "expanded trig",
              aliases: ["trig expanded"], kinds: [.other, .exactReal], tier: .v12),
        .init(.powerReduced, "write trig powers and products as sums", label: "Power-reduced",
              aliases: ["power-reduced", "reduce powers", "power reduction", "product to sum"], kinds: [.other, .exactReal], tier: .v12),
        .init(.expandedLogs, "split logs with positive arguments", label: "Expanded logs",
              aliases: ["expand logs", "split logs"], kinds: [.other, .exactReal], tier: .v12),
        .init(.condensed, "combine logs with the same valid base", canonical: "one log",
              aliases: ["condensed", "condense", "combine logs"], kinds: [.other, .exactReal], tier: .v12),
        .init(.denested, "split a nested square root",
              aliases: ["denest"], kinds: [.exactReal], tier: .v12),
        .init(.series, "Taylor polynomial with a remainder", kinds: [.series], tier: .v12),
        .init(.coefficients, "polynomial or line fit coefficients", kinds: [.polynomial, .lineFit], tier: .v12),
        .init(.equation, "equation of the fitted line", kinds: [.lineFit], tier: .v12),
        .init(.vertex, "complete the square", label: "Vertex form", canonical: "vertex form",
              aliases: ["vertex", "completed square"], kinds: [.polynomial], tier: .v12),
        .init(.horner, "nested powers for evaluation", label: "Horner form", canonical: "horner form",
              aliases: ["horner", "nested", "nested polynomial"], kinds: [.polynomial], tier: .v12),
        .init(.collected, "group terms by powers of a variable", kinds: [.polynomial], tier: .v12),
        .init(.combined, "combine into one fraction", aliases: ["together", "reduced"], kinds: [.rationalExpression]),
        .init(.partialFractions, "sum of simpler rational terms", label: "Partial fractions",
              aliases: ["partial fraction", "partial fraction decomposition", "decomposed", "apart", "pfd"], kinds: [.rationalExpression]),
        .init(.longDivision, "polynomial quotient and remainder", label: "Long division",
              aliases: ["division", "polynomial division", "mixed"], kinds: [.rationalExpression]),
        .init(.rectangular, "real and imaginary parts", aliases: ["cartesian", "rect", "a+bi", "standard form"], kinds: complex),
        .init(.polar, "magnitude and phase", aliases: ["angle", "phasor", "r∠θ", "magnitude and angle", "cis"], kinds: complex),
        .init(.exponential, "magnitude times a complex exponential", aliases: ["euler form", "exp form", "re^iθ"], kinds: complex),
        .init(.radians, "angle measured in radians", kinds: angle),
        .init(.degrees, "angle measured in degrees", kinds: angle),
        .init(.turns, "angle measured in turns", kinds: angle),
        .init(.dms, "degrees, arcminutes and arcseconds", label: "DMS",
              aliases: ["degrees minutes seconds"], kinds: angle, tier: .v12),
        .init(.mixedUnits, "quantity in several units", label: "Mixed units", aliases: MixedUnits.spellings.flatMap { $0.1 }, kinds: quantity, tier: .v12),
        .init(.boolean, "truth value", label: "true/false", aliases: ["true/false"], kinds: [.boolean]),
        .init(.number, "truth value as zero or one", kinds: [.boolean]),
        .init(.rref, "reduced row echelon form", label: "RREF", aliases: ["reduced row echelon form"], kinds: [.matrix]),
        .init(.basis, "basis vectors as rows", aliases: ["basis vectors"], kinds: [.matrix]),
        .init(.residues, "least nonnegative residues", kinds: [.matrix]),
        .init(.solutions, "solutions of an equation system", kinds: [.solutions], tier: .v12),
        .init(.intervals, "real sets in interval or set notation", kinds: [.solutions], tier: .v12),
        .init(.inequality, "real sets written with comparison signs", kinds: [.solutions], tier: .v12),
        .init(.augmentedRREF, "reduced coefficients and right-hand side", label: "Augmented RREF",
              aliases: ["augmented-rref"], kinds: [.solutions], tier: .v12),
        .init(.congruence, "residue and modulus", kinds: [.congruence]),
        .init(.pair, "residue and modulus as a pair", kinds: [.congruence]),
        .init(.bezout, "greatest divisor and coefficients", label: "Bézout", aliases: ["bézout"], kinds: [.bezout]),
        .init(.tuple, "ordered values", kinds: [.bezout, .tuple]),
        .init(.list, "list of values", kinds: [.list]),
        .init(.date, "calendar date with weekday", kinds: [.date], tier: .v12),
        .init(.isoDate, "calendar date as YYYY-MM-DD", label: "ISO date", kinds: [.date], tier: .v12),
        .init(.weeksDays, "calendar days grouped into weeks", label: "Weeks + days", canonical: "weeks and days",
              aliases: ["weeks + days"], kinds: [.calendarDays], tier: .v12),
        .init(.calendarHours, "calendar days in 24-hour blocks", label: "Hours", kinds: [.calendarDays], tier: .v12),
        .init(.weekday, "day of the week", aliases: ["day of week", "day of the week"], kinds: [.date], tier: .v12),
        .init(.duration, "elapsed hours, minutes and seconds", label: "h:mm:ss",
              aliases: ["h:mm:ss", "elapsed", "elapsed time"], kinds: [.duration, .quantity], tier: .v12),
        .init(.durationUnit, "elapsed time in the requested unit", label: "Time unit", kinds: [.duration], tier: .v12),
        .init(.utc, "timestamp at zero UTC offset", label: "UTC", kinds: [.instant], tier: .v12),
        .init(.offset, "timestamp in its original offset", kinds: [.instant], tier: .v12),
        .init(.epoch, "seconds since the Unix epoch", aliases: ["unix", "unix time", "epoch seconds"], kinds: [.instant], tier: .v12),
        .init(.latex, "latex source", label: "LaTeX", aliases: ["tex"]),
        .init(.code, "source code", aliases: ["python"]),
    ]

    static let byID = Dictionary(uniqueKeysWithValues: forms.map { ($0.id, $0) })
    private static let bySpelling = Dictionary(grouping: forms.flatMap { word in
        ([word.canonical] + word.aliases).map { ($0, word) }
    }, by: { $0.0 }).mapValues { $0.map(\.1) }

    struct Target {
        let phrase: Substring
        let filler: [Substring]
        let key: String
        let forms: [FormWord]
        let machineWord: MachineWord?
        var id: FormID? { forms.first?.id }
        var baseTitle: String? {
            if key == "duodecimal" { return "Base 12" }
            if key.hasPrefix("base ") || key.hasPrefix("radix ") { return "Base " + key.split(separator: " ", maxSplits: 1)[1] }
            return legacyBases[key]
        }
        var nativeUnit: Bool { [.degrees, .radians, .turns].contains(id) }
        var conflictName: String {
            if let baseTitle { return baseTitle.lowercased() }
            if let machineWord { return machineWord.phrase }
            return forms.count > 1 ? key : forms.first?.canonical ?? key
        }
    }

    private static let legacyBases = ["oct": "Octal", "octal": "Octal", "roman": "Roman",
                                      "bijective": "Bijective", "sexagesimal": "Sexagesimal"]
    enum Rewrite: String {
        case simplify = "simplified"
        case rationalize = "rationalized"

        init?(spelling: String) {
            switch spelling {
            case "simplify", "simplified", "simplest": self = .simplify
            case "rationalize", "rationalise", "rationalized", "rationalised": self = .rationalize
            default: return nil
            }
        }
    }
    static func spelling(_ phrase: Substring) -> String {
        phrase.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    static func target(_ text: Substring, after connector: Substring? = nil) -> Target? {
        // Try the whole phrase before dropping filler, e.g. "standard form".
        guard text.prefix(65).utf8.count <= 64 else { return nil }
        var phrase = text
        var filler: [Substring] = []
        if let leading = phrase.prefixMatch(of: article) {
            filler.append(Reading.trimmed(leading.0))
            phrase = phrase[leading.range.upperBound...]
        }
        func match(_ phrase: Substring, filler: [Substring]) -> Target? {
            let key = spelling(phrase)
            if let connector, !MixedUnits.isFormConnector(connector), MixedUnits(phrase: key) != nil { return nil }
            let word = key.contains("-bit binary") || key.hasPrefix("int") || key.hasPrefix("uint") ? MachineWord(key) : nil
            let forms = if word != nil { [byID[.binaryWidth]!] }
                else { bySpelling[key] ?? [] }
            let base = key.hasPrefix("base ") || key.hasPrefix("radix ") || key == "duodecimal" || legacyBases[key] != nil
            guard !phrase.isEmpty, !forms.isEmpty && key != "base" || base || key == "rounded" ||
                    Rewrite(spelling: key) != nil else { return nil }
            return Target(phrase: phrase, filler: filler, key: key,
                          forms: forms.isEmpty && base ? [byID[.base]!] : forms, machineWord: word)
        }
        if let whole = match(phrase, filler: filler) { return whole }
        if let suffix = phrase.firstMatch(of: trailingFiller) {
            return match(phrase[..<suffix.range.lowerBound], filler: filler + [suffix.1])
        }
        return nil
    }

    static func commaForm(_ text: Substring) -> Bool {
        guard let target = target(text), target.forms.allSatisfy(\.shipped) else { return false }
        if target.key.hasPrefix("base ") || target.key.hasPrefix("radix ") {
            let base = target.key.split(separator: " ", maxSplits: 1)[1]
            return ["pi", "π", "e"].contains(base) || Int(base).map { (2...36).contains($0) } == true
        }
        return true
    }

    static func isPartialForm(_ phrase: Substring) -> Bool {
        guard phrase.prefix(41).utf8.count <= 40 else { return false }
        let text = phrase.prefixMatch(of: article).map { phrase[$0.range.upperBound...] } ?? phrase
        let prefix = spelling(text)
        return !prefix.isEmpty && prefix != "in" &&
            (bySpelling.keys.contains { $0 != prefix && $0.hasPrefix(prefix) } || !machineCompletions(prefix).isEmpty)
    }

    static func machineCompletions(_ prefix: String) -> [FormWord] {
        let qualifier: String
        let alias: String
        if prefix.hasPrefix("signed") || prefix.hasPrefix("int") {
            qualifier = "signed "
            alias = "int"
        } else if prefix.hasPrefix("unsigned") || prefix.hasPrefix("uint") {
            qualifier = "unsigned "
            alias = "uint"
        } else if prefix.first?.asciiValue.map({ (48...57).contains($0) }) == true {
            qualifier = ""
            alias = ""
        } else { return [] }

        let standard = [8, 16, 32, 64]
        var widths = standard
        if let digits = prefix.prefixMatch(of: /(?:(?:signed|unsigned) )?([0-9]+)/),
           let width = Int(digits.1), (1...64).contains(width), !widths.contains(width) {
            widths.append(width)
        }
        guard let entry = byID[.binaryWidth] else { return [] }
        return widths.compactMap { width in
            let phrase = "\(qualifier)\(width)-bit binary"
            let aliases = !alias.isEmpty && standard.contains(width) ? ["\(alias)\(width)"] : []
            guard phrase != prefix, !aliases.contains(prefix),
                  phrase.hasPrefix(prefix) || aliases.contains(where: { $0.hasPrefix(prefix) }) else { return nil }
            return FormWord(entry.id, entry.description, label: "Binary (\(width)-bit)", canonical: phrase,
                            aliases: aliases, kinds: entry.kinds, tier: entry.tier)
        }
    }

    static func correction(for phrase: Substring) -> String? {
        guard phrase.prefix(41).utf8.count <= 40 else { return nil }
        let text = spelling(phrase)
        guard text.count >= 3, text.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        let matches = bySpelling.keys.filter { candidate in
            guard abs(candidate.count - text.count) <= 1 else { return false }
            let same = zip(candidate, text).prefix(while: { $0 == $1 }).count
            let a = candidate.dropFirst(same), b = text.dropFirst(same)
            if a.count == b.count { return a.dropFirst() == b.dropFirst() }
            return a.count > b.count ? a.dropFirst() == b : a == b.dropFirst()
        }.sorted()
        return matches.first.flatMap { bySpelling[$0]?.first?.canonical }
    }

    static func formID(_ name: String) -> FormID? {
        FormID(rawValue: name) ?? bySpelling[name.lowercased()]?.first?.id
    }

    static func form(for spelling: String, kind: ResultKind) -> FormID? {
        bySpelling[spelling]?.first { $0.kinds.contains(kind) }?.id
    }
}
