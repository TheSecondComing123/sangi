import Foundation

enum IntegerResult: Codable, Equatable, Sendable {
    case bezout(gcd: String, a: String, b: String, s: String, t: String)
    case congruence(residue: String, modulus: String)
    case sequence([String])

    func text(numeral: (String) -> String = { $0 }, variable: String = "x") -> String {
        func operand(_ value: String) -> String {
            value.hasPrefix("−") ? "(\(numeral(value)))" : numeral(value)
        }
        switch self {
        case .bezout(let gcd, let a, let b, let s, let t):
            let trailing = t.hasPrefix("−") ? " − \(numeral(String(t.dropFirst())))" : " + \(numeral(t))"
            return "\(numeral(gcd)) = \(numeral(s))·\(operand(a))\(trailing)·\(operand(b))"
        case .congruence(let residue, let modulus):
            return "\(variable) ≡ \(numeral(residue)) (mod \(numeral(modulus)))"
        case .sequence(let values):
            return "[" + values.map(numeral).joined(separator: ", ") + "]"
        }
    }

    @MainActor var spoken: String {
        func say(_ n: String) -> String { MathNode.number(n).spoken }
        switch self {
        case .bezout(let gcd, let a, let b, let s, let t):
            let trailing = t.hasPrefix("−") ? "minus \(say(String(t.dropFirst())))" : "plus \(say(t))"
            return "\(say(gcd)) equals \(say(s)) times \(say(a)) \(trailing) times \(say(b))"
        case .congruence(let residue, let modulus):
            return "x is congruent to \(say(residue)) modulo \(say(modulus))"
        case .sequence(let values):
            return values.map(say).joined(separator: ", ")
        }
    }
}

extension Answer {
    var integerForms: [AnswerForm] {
        switch native?.integerForm {
        case .boolean: [.boolean, .number]
        case .bezout: [.bezout, .tuple]
        case .congruence: [.congruence, .pair]
        case .list: [.list]
        case .tuple: [.tuple]
        default: []
        }
    }

    func displayingIntegerForm(_ form: AnswerForm) -> Answer? {
        guard integerForms.contains(form) else { return nil }
        var result = self
        if form == .boolean { return result }
        if form == .number {
            result.text = text == "true" ? "1" : "0"
            result.tree = .number(result.text)
            return result
        }
        guard case .vector(let nodes) = tree else { return nil }
        let values = nodes.compactMap { $0.exactCopy(.unicode) }
        guard values.count == nodes.count else { return nil }
        let view: IntegerResult
        switch form {
        case .bezout:
            guard values.count == 3, let operands = native?.bezoutOperands, operands.count == 2 else { return nil }
            let a = operands[0].replacingOccurrences(of: "-", with: "−")
            let b = operands[1].replacingOccurrences(of: "-", with: "−")
            view = .bezout(gcd: values[0], a: a, b: b, s: values[1], t: values[2])
        case .congruence:
            guard values.count == 2 else { return nil }
            view = .congruence(residue: values[0], modulus: values[1])
        default:
            view = .sequence(values)
        }
        result.text = view.text()
        result.tree = .integerResult(view)
        return result
    }
}
