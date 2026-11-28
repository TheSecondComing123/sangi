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

/// An answer's display structure, decoded from the engine's JSON.
indirect enum MathNode: Codable, Equatable, Sendable {
    case number(String)
    case variable(String)
    case unit(String)
    case text(String)
    case add([MathNode])
    case multiply([MathNode])
    case divide(MathNode, MathNode)
    case power(MathNode, MathNode)
    case negate(MathNode)
    case function(String, [MathNode])
    case vector([MathNode])
    case interval(String, lower: MathNode, upper: MathNode, closedLower: Bool, closedUpper: Bool)
    case solutions(String, approximate: Bool, [MathNode])
    case plot([PlotSeries])
    case parens(MathNode)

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
        case ("n", _): self = .number(string)
        case ("v", _): self = .variable(string)
        case ("u", _): self = .unit(string)
        case ("x", _): self = .text(string)
        case ("+", _): self = .add(children)
        case ("*", _): self = .multiply(children)
        case ("/", 2): self = .divide(children[0], children[1])
        case ("^", 2): self = .power(children[0], children[1])
        case ("-", 1): self = .negate(children[0])
        case ("f", _): self = .function(string, children)
        case ("[", _): self = .vector(children)
        case ("interval", 2) where rest.count == 5:
            self = .interval(string, lower: children[0], upper: children[1], closedLower: rest[3] as? Bool == true,
                             closedUpper: rest[4] as? Bool == true)
        case ("solutions", _): self = .solutions(string, approximate: rest.dropFirst().first as? Bool == true, children)
        case ("plot", _):
            let curves = rest.compactMap(PlotSeries.init(json:))
            guard curves.count == rest.count, !curves.isEmpty else { return nil }
            self = .plot(curves)
        default: return nil
        }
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
    var isVector: Bool { if case .vector = self { true } else { false } }

    var isNumeral: Bool {
        switch self {
        case .number, .power(.number, _): true
        default: false
        }
    }
    var isAtom: Bool {
        switch self {
        case .number(let v): !v.hasPrefix("−") && !v.hasPrefix("-") && !v.contains("/") && !v.contains("∕")
        case .variable, .unit, .text, .function, .vector, .parens: true
        default: false
        }
    }
}
