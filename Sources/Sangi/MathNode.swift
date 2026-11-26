import Foundation

/// An answer's display structure, decoded from the engine's JSON.
indirect enum MathNode: Codable, Sendable {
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
        default: return nil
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
        case .number(let v): !v.hasPrefix("−") && !v.contains("/")
        case .variable, .unit, .text, .function, .vector, .parens: true
        default: false
        }
    }
}
