import Foundation

struct PlotSeries: Codable, Equatable, Sendable {
    struct Point: Codable, Equatable, Sendable {
        let x: Double
        let y: Double
    }
    var label: String
    let segments: [[Point]]

    init?(json: Any) {
        guard let line = json as? [Any], let label = line.first as? String else { return nil }
        self.label = label
        var paths: [[Point]] = []
        for element in line.dropFirst() {
            if element is NSNull { paths.append([]); continue }
            if let coordinates = element as? [Double], coordinates.count == 2, !paths.isEmpty {
                paths[paths.count - 1].append(Point(x: coordinates[0], y: coordinates[1]))
            }
        }
        segments = paths.filter { $0.count > 1 }
        if segments.isEmpty { return nil }
    }
}

struct RealSetNotation: Codable, Equatable, Sendable {
    struct Interval: Codable, Equatable, Sendable {
        let lower, upper: MathNode?
        let closedLower, closedUpper: Bool

        var point: MathNode? { lower == upper ? lower : nil }
    }

    enum Contents: Codable, Equatable, Sendable {
        case intervals([Interval])
        case excluding([MathNode])
    }

    enum Element {
        case math(MathNode)
        case mark(String)
    }

    let variable: String
    let inequality: Bool
    let contents: Contents

    var elements: [Element] {
        let name = Element.math(.variable(variable))
        let allReals: [Element] = inequality ? [name, .mark("∈"), .mark("ℝ")] : [.mark("ℝ")]
        switch contents {
        case .excluding(let holes):
            if holes.isEmpty { return allReals }
            if inequality {
                return allReals + [.mark(",")] + holes.enumerated().flatMap { index, hole in
                    (index == 0 ? [] : [.mark("and")]) + [name, .mark("≠"), .math(hole)]
                }
            }
            return [.mark("ℝ"), .mark("∖"), .mark("{")]
                + holes.enumerated().flatMap { index, hole in (index == 0 ? [] : [.mark(",")]) + [.math(hole)] }
                + [.mark("}")]
        case .intervals(let intervals):
            return intervals.enumerated().flatMap { index, interval -> [Element] in
                let separator: [Element] = index == 0 ? [] : [.mark(inequality ? "or" : "∪")]
                if let point = interval.point {
                    return separator + (inequality ? [name, .mark("="), .math(point)] : [.mark("{"), .math(point), .mark("}")])
                }
                let low = interval.lower.map(Element.math)
                let high = interval.upper.map(Element.math)
                if low == nil && high == nil { return allReals }
                let left = Element.mark(interval.closedLower ? "≤" : "<")
                let right = Element.mark(interval.closedUpper ? "≤" : "<")
                if !inequality {
                    return separator + [.mark(interval.closedLower ? "[" : "("), low ?? .math(.negate(.variable("∞"))),
                                        .mark(","), high ?? .math(.variable("∞")), .mark(interval.closedUpper ? "]" : ")")]
                }
                if let low, let high { return separator + [low, left, name, right, high] }
                if let high { return separator + [name, right, high] }
                if let low { return separator + [name, .mark(interval.closedLower ? "≥" : ">"), low] }
                return allReals
            }
        }
    }

    @MainActor var spoken: String {
        switch contents {
        case .excluding(let holes):
            let exclusions = holes.map(\.spoken).joined(separator: ", ")
            return holes.isEmpty ? "All real numbers" : "All real numbers except " + exclusions
        case .intervals(let intervals):
            let parts = intervals.map { interval -> String in
                if let point = interval.point { return "equals " + point.spoken }
                if let lower = interval.lower, let upper = interval.upper {
                    return "is between " + lower.spoken + (interval.closedLower ? ", inclusive, and " : ", exclusive, and ")
                        + upper.spoken + (interval.closedUpper ? ", inclusive" : ", exclusive")
                }
                if let upper = interval.upper {
                    return "is less than " + (interval.closedUpper ? "or equal to " : "") + upper.spoken
                }
                if let lower = interval.lower {
                    return "is greater than " + (interval.closedLower ? "or equal to " : "") + lower.spoken
                }
                return "can be any real number"
            }
            return variable + " " + parts.joined(separator: ", or ")
        }
    }
}

struct ContinuedFractionNotation: Codable, Equatable, Sendable {
    let terms: [String]
    let periodStart: Int?
    let truncated: Bool

    private func separator(at index: Int) -> String {
        switch index {
        case 0: ""
        case 1: "; "
        default: ", "
        }
    }

    var prefix: String {
        let end = periodStart ?? terms.count
        let numbers = terms.prefix(end).indices.map { separator(at: $0) + terms[$0] }.joined()
        return numbers + (periodStart.map(separator(at:)) ?? (truncated ? (terms.count == 1 ? "; …" : ", …") : ""))
    }

    var period: String {
        guard let periodStart else { return "" }
        return terms[periodStart...].indices.map { index in
            (index == periodStart ? "" : separator(at: index)) + terms[index]
        }.joined()
    }
}

/// An answer's display structure, decoded from the engine's JSON.
indirect enum MathNode: Codable, Equatable, Sendable {
    case continuedFraction(ContinuedFractionNotation)
    case temporal(String, String)
    case number(String)
    case variable(String)
    case unit(String)
    case text(String)
    case formWord(String)
    case filler(String)
    case add([MathNode])
    case multiply([MathNode])
    struct HornerStep: Codable, Equatable, Sendable {
        let factor: MathNode
        let offset: MathNode?
    }
    case horner(MathNode, [HornerStep])
    case divide(MathNode, MathNode)
    case mixed(MathNode, MathNode)
    enum PhaseNotation: String, Codable, Sendable {
        case radians, degrees, exponential
    }
    case complexPhase(MathNode, MathNode, PhaseNotation)
    case power(MathNode, MathNode)
    case negate(MathNode)
    enum Angle: String, Codable, Sendable {
        case degrees, radians, explicit
    }
    case function(String, [MathNode], angle: Angle? = nil)
    case vector([MathNode])
    case coefficients([MathNode])
    case formalVariable(String)
    case echelon(MathNode)
    case augmentedRREF(names: [String], rows: [[MathNode]])
    case affineSolution(names: [String], parameters: [String], complex: Bool,
                        particular: [MathNode], directions: [[MathNode]])
    case basis(MathNode, ambientDimension: Int)
    case integerResult(IntegerResult)
    case interval(String, lower: MathNode, upper: MathNode, closedLower: Bool, closedUpper: Bool)
    case realSet(RealSetNotation)
    case bigO(MathNode)
    case closedSum(variable: String, lower: String, formula: MathNode)
    case lineFit(slope: MathNode, intercept: MathNode, equation: MathNode?, approximate: Bool)
    case solutions(String, approximate: Bool, [MathNode], compact: MathNode? = nil)
    case plusMinus(MathNode?, MathNode)
    case solutionSet(String, complex: Bool, excluding: [MathNode], restricted: Bool)
    case plot([PlotSeries])
    case parens(MathNode)
    case unitParts([MathNode], negative: Bool)

    init?(json: String) {
        guard let data = json.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: data) else { return nil }
        self.init(value)
    }

    private init?(_ value: Any) {
        guard let array = value as? [Any], let tag = array.first as? String else { return nil }
        let rest = Array(array.dropFirst())
        let string = rest.first as? String ?? ""
        let children = rest.compactMap { MathNode($0) }
        switch (tag, children.count) {
        case ("continued-fraction", _):
            guard rest.count == 3, let start = rest[0] as? Int,
                  let truncated = rest[1] as? Bool, let terms = rest[2] as? [String],
                  !terms.isEmpty, terms.count <= 128, (-1..<terms.count).contains(start),
                  start < 0 || !truncated else { return nil }
            self = .continuedFraction(.init(terms: terms, periodStart: start < 0 ? nil : start, truncated: truncated))
        case ("n", _): self = .number(string)
        case ("v", _): self = .variable(string)
        case ("u", _): self = .unit(string)
        case ("x", _): self = .text(string)
        case ("+", _): self = .add(children)
        case ("*", _): self = .multiply(children)
        case ("horner", 1):
            var steps: [HornerStep] = []
            for item in rest.dropFirst() {
                guard let entry = item as? [Any], (2...3).contains(entry.count),
                      entry[0] as? String == "horner-step", let factor = MathNode(entry[1]) else { return nil }
                let offset = entry.count == 3 ? MathNode(entry[2]) : nil
                guard entry.count == 2 || offset != nil else { return nil }
                steps.append(HornerStep(factor: factor, offset: offset))
            }
            guard !steps.isEmpty, steps.count <= 128 else { return nil }
            self = .horner(children[0], steps)
        case ("/", 2): self = .divide(children[0], children[1])
        case ("unit-parts", 1...3):
            guard let negative = rest.first as? Bool, rest.count == children.count + 1 else { return nil }
            self = .unitParts(children, negative: negative)
        case ("mixed", 2): self = .mixed(children[0], children[1])
        case ("parens", 1): self = .parens(children[0])
        case ("complex-phase", 2):
            guard let notation = PhaseNotation(rawValue: string) else { return nil }
            self = .complexPhase(children[0], children[1], notation)
        case ("^", 2): self = .power(children[0], children[1])
        case ("-", 1): self = .negate(children[0])
        case ("f", _):
            self = .function(string, children, angle: (rest.dropFirst().first as? String).flatMap(Angle.init(rawValue:)))
        case ("[", _): self = .vector(children)
        case ("coefficients", _): self = .coefficients(children)
        case ("formal-variable", _): self = .formalVariable(string)
        case ("rref", 1): self = .echelon(children[0])
        case ("augmented-rref", _):
            guard let names = rest.first as? [String] else { return nil }
            let rows = Self.rows(of: rest.dropFirst().compactMap { MathNode($0) })
            guard let width = rows.first?.count, width > 1,
                  rows.allSatisfy({ $0.count == width }), names.isEmpty || names.count == width - 1 else { return nil }
            self = .augmentedRREF(names: names, rows: rows)
        case ("affine-solution", _) where rest.count > 3:
            let vectors = rest.dropFirst(3).compactMap { MathNode($0) }
            guard let names = rest[0] as? [String], let parameters = rest[1] as? [String],
                  let complex = rest[2] as? Bool, case .vector(let particular)? = vectors.first,
                  !particular.isEmpty, names.isEmpty || names.count == particular.count,
                  parameters.count == vectors.count - 1 else { return nil }
            let directions = Self.rows(of: vectors)
            guard directions.allSatisfy({ $0.count == particular.count }) else { return nil }
            self = .affineSolution(names: names, parameters: parameters, complex: complex, particular: particular,
                                   directions: Array(directions.dropFirst()))
        case ("basis", 1):
            guard let dimension = rest.first as? Int, (1...32).contains(dimension) else { return nil }
            self = .basis(children[0], ambientDimension: dimension)
        case ("interval", 2) where rest.count == 5:
            self = .interval(string, lower: children[0], upper: children[1], closedLower: rest[3] as? Bool == true,
                             closedUpper: rest[4] as? Bool == true)
        case ("big-o", 1): self = .bigO(children[0])
        case ("closed-sum", 1):
            guard rest.count == 3, let lower = rest[1] as? String else { return nil }
            self = .closedSum(variable: string, lower: lower, formula: children[0])
        case ("line-fit", 2...3):
            guard let approximate = rest.first as? Bool, rest.count == children.count + 1 else { return nil }
            self = .lineFit(slope: children[0], intercept: children[1],
                            equation: children.count == 3 ? children[2] : nil, approximate: approximate)
        case ("real-set", _) where rest.count >= 3:
            guard let variable = rest[0] as? String, let domain = rest[1] as? Bool,
                  let inequality = rest[2] as? Bool else { return nil }
            let contents: RealSetNotation.Contents
            if domain {
                guard children.count == rest.count - 3 else { return nil }
                contents = .excluding(children)
            } else {
                let intervals = rest.dropFirst(3).compactMap { item -> RealSetNotation.Interval? in
                    guard let bounds = item as? [Any], bounds.count == 5, bounds[0] as? String == "bounds",
                          let closedLower = bounds[1] as? Bool, let closedUpper = bounds[2] as? Bool,
                          let lower = MathNode(bounds[3]), let upper = MathNode(bounds[4]) else { return nil }
                    return .init(lower: lower == .negate(.variable("∞")) ? nil : lower,
                                 upper: upper == .variable("∞") ? nil : upper,
                                 closedLower: closedLower, closedUpper: closedUpper)
                }
                guard !intervals.isEmpty, intervals.count == rest.count - 3 else { return nil }
                contents = .intervals(intervals)
            }
            self = .realSet(.init(variable: variable, inequality: inequality, contents: contents))
        case ("solutions", _):
            let compact = rest.last.flatMap { entry -> MathNode? in
                guard let marker = entry as? [Any], marker.count == 2, marker.first as? String == "compact" else { return nil }
                return MathNode(marker[1])
            }
            self = .solutions(string, approximate: rest.dropFirst().first as? Bool == true, children, compact: compact)
        case ("plus-minus", _) where rest.count == 2:
            guard let magnitude = MathNode(rest[1]) else { return nil }
            self = .plusMinus(MathNode(rest[0]), magnitude)
        case ("solution-set", _):
            self = .solutionSet(string, complex: rest.dropFirst().first as? Bool == true, excluding: children,
                                restricted: rest.dropFirst(2).first as? Bool == true)
        case ("plot", _):
            let curves = rest.compactMap(PlotSeries.init(json:))
            guard curves.count == rest.count, !curves.isEmpty else { return nil }
            self = .plot(curves)
        default: return nil
        }
    }

    static func polarAngle(_ phase: MathNode, _ notation: PhaseNotation) -> MathNode {
        if notation == .degrees {
            let degrees: MathNode = if case .function("atan2", _, _) = phase {
                .parens(.divide(.multiply([.number("180"), phase]), .variable("π")))
            } else { phase }
            return .multiply([degrees, .unit("°")])
        }
        if case .divide = phase.unsignedTerm ?? phase { return .parens(phase) }
        return phase
    }

    static func imaginaryPhase(_ phase: MathNode) -> MathNode {
        switch phase {
        case .negate(let value): return .negate(imaginaryPhase(value))
        case .divide(let a, let b): return .divide(imaginaryPhase(a), b)
        case .multiply(let factors) where factors.last == .variable("π"):
            return .multiply(Array(factors.dropLast()) + [.variable("i"), .variable("π")])
        case .variable("π"): return .multiply([.variable("i"), phase])
        default: return .multiply([phase, .variable("i")])
        }
    }

    static func euler(_ magnitude: MathNode, _ phase: MathNode) -> MathNode {
        let power = MathNode.power(.variable("e"), imaginaryPhase(phase))
        return magnitude == .number("1") ? power : .multiply([magnitude, power])
    }

    static func rows(of items: [MathNode]) -> [[MathNode]] {
        guard items.contains(where: \.isVector) else { return [items] }
        return items.map { item in
            if case .vector(let cells) = item { return cells }
            return [item]
        }
    }

    var isSum: Bool { if case .add = self { true } else { false } }
    /// Starts and ends with digits, so two side by side need a · between them (2³ · 3² · 5).
    var isVector: Bool {
        switch self {
        case .vector, .echelon, .basis, .augmentedRREF: true
        default: false
        }
    }

    var isEchelon: Bool { if case .echelon = self { true } else { false } }

    var matrixRows: [[MathNode]]? {
        switch self {
        case .echelon(let matrix), .basis(let matrix, _): matrix.matrixRows
        case .augmentedRREF(_, let rows): rows
        case .vector(let rows) where rows.first?.isVector == true: Self.rows(of: rows)
        default: nil
        }
    }

    var isNumeral: Bool {
        switch self {
        case .number, .power(.number, _): true
        default: false
        }
    }
    var isAtom: Bool {
        switch self {
        case .number(let v): !v.hasPrefix("−") && !v.hasPrefix("-") && !v.contains("/") && !v.contains("∕")
        case .variable, .formalVariable, .unit, .text, .function, .vector, .coefficients, .parens: true
        default: false
        }
    }

    var hasSymbolicRoots: Bool {
        guard case .solutions(_, _, let roots, _) = self else { return false }
        return roots.contains(where: \.hasFreeVariable)
    }

    private var hasFreeVariable: Bool {
        switch self {
        case .variable(let name): !["π", "e", "i"].contains(name)
        case .add(let terms), .multiply(let terms), .function(_, let terms, _):
            terms.contains(where: \.hasFreeVariable)
        case .divide(let a, let b), .power(let a, let b): a.hasFreeVariable || b.hasFreeVariable
        case .horner: true
        case .negate(let term), .parens(let term): term.hasFreeVariable
        default: false
        }
    }

    var hasAngleConvention: Bool {
        switch self {
        case .function(_, let args, let angle): angle != nil || args.contains(where: \.hasAngleConvention)
        case .add(let terms), .multiply(let terms), .vector(let terms), .solutions(_, _, let terms, _):
            terms.contains(where: \.hasAngleConvention)
        case .divide(let a, let b), .power(let a, let b), .interval(_, let a, let b, _, _):
            a.hasAngleConvention || b.hasAngleConvention
        case .negate(let term), .parens(let term): term.hasAngleConvention
        default: false
        }
    }
}
