import AppKit
import CryptoKit

/// The public representation and the private value travel on the same item.
struct ResultClipboard: Sendable {
    static let type = NSPasteboard.PasteboardType("app.sangi.result")
    static let maxBytes = 64 * 1024
    private static let spectrumSealKey = SymmetricKey(size: .bits256)

    struct Payload: Codable, Sendable, Equatable {
        struct Interpretation: Codable, Sendable, Equatable {
            let expression: String
            let degrees: Bool
            let caretIsXOR: Bool
            var searchRange: String? = nil
        }

        let v: Int
        let value: String
        let conditions: [Condition]
        let fidelity: Fidelity
        let interpretation: Interpretation
        let form: FormID
        var automaticRule: SelectionRule? = nil
        var precision: FormRequest.Parameter? = nil
        var radix: Int? = nil
        var machineWord: MachineWord? = nil
        var mixedUnits: MixedUnits? = nil
    }

    private struct Envelope: Codable {
        let payload: Payload
        let digest: Data

        // Keep the v1 fields at the top level with the digest.
        init(payload: Payload, digest: Data) {
            self.payload = payload
            self.digest = digest
        }

        enum Keys: CodingKey { case digest }
        init(from decoder: Decoder) throws {
            payload = try Payload(from: decoder)
            digest = try decoder.container(keyedBy: Keys.self).decode(Data.self, forKey: .digest)
        }

        func encode(to encoder: Encoder) throws {
            try payload.encode(to: encoder)
            var fields = encoder.container(keyedBy: Keys.self)
            try fields.encode(digest, forKey: .digest)
        }
    }

    let text: String
    let data: Data?

    init(text: String, data: Data? = nil) {
        self.text = text
        self.data = data
    }

    init(text: String, payload: Payload) {
        self.text = text
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let digest = Self.digest(text, payload, encoder: encoder),
           let data = try? encoder.encode(Envelope(payload: payload, digest: digest)), data.count <= Self.maxBytes {
            self.data = data
        } else {
            self.data = nil
        }
    }

    var payload: Payload? {
        guard let data, data.count <= Self.maxBytes, text.utf8.count <= Self.maxBytes,
              Self.boundedJSON(data),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.payload.isValid else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard envelope.digest == Self.digest(text, envelope.payload, encoder: encoder) else { return nil }
        return envelope.payload
    }

    private static func digest(_ text: String, _ payload: Payload, encoder: JSONEncoder) -> Data? {
        guard let representation = try? encoder.encode(payload) else { return nil }
        if payload.value.hasPrefix("spectrum-certified ") {
            // A clipboard writer can supply its own digest. Only proof issued
            // by this process can be restored without rerunning isolation.
            var seal = HMAC<SHA256>(key: spectrumSealKey)
            seal.update(data: Data(text.utf8))
            seal.update(data: Data([0]))
            seal.update(data: representation)
            return Data(seal.finalize())
        }
        var hash = SHA256()
        hash.update(data: Data(text.utf8))
        hash.update(data: Data([0]))
        hash.update(data: representation)
        return Data(hash.finalize())
    }

    private static func boundedJSON(_ data: Data) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { inString = false }
            } else {
                switch byte {
                case 34: inString = true
                case 91, 123:
                    depth += 1
                    if depth > 32 { return false }
                case 93, 125:
                    depth -= 1
                    if depth < 0 { return false }
                default: break
                }
            }
        }
        return depth == 0 && !inString
    }

    @MainActor init?(reading pasteboard: NSPasteboard) {
        guard let item = pasteboard.pasteboardItems?.first,
              let text = item.string(forType: .string) else { return nil }
        self.init(text: text, data: item.data(forType: Self.type))
    }

    @MainActor func write(to pasteboard: NSPasteboard) -> Bool {
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string) else { return false }
        if let data { item.setData(data, forType: Self.type) }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }
}

private extension ResultClipboard.Payload {
    var isValid: Bool {
        guard v == 1, !value.isEmpty, value.utf8.count <= 60 * 1024, !value.utf8.contains(0),
              !interpretation.expression.isEmpty, interpretation.expression.utf8.count <= 20_000,
              !interpretation.expression.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              conditions.count <= 32 else { return false }
        if let searchRange = interpretation.searchRange,
           searchRange.wholeMatch(of: /−?[0-9]{1,12}…−?[0-9]{1,12}/) == nil { return false }
        if let automaticRule {
            guard let choice = AnswerForm(idOrLegacyAlias: form.rawValue),
                  DefaultSelection(form: choice, rule: automaticRule).formatRequest?.form == form else { return false }
        }
        if let precision, form != .decimal || !precision.isValidPrecision || automaticRule != nil { return false }
        if let radix, form != .base || !(2...36).contains(radix) { return false }
        if form == .binaryWidth ? machineWord?.isValid != true : machineWord != nil { return false }
        return conditions.allSatisfy { condition in
            let predicate = condition.predicate
            switch predicate.kind {
            case .notEqual:
                guard let symbol = predicate.symbol, let excluded = predicate.value,
                      predicate.expression == nil else { return false }
                return Reading.conditionAnnotation(in: "1  (\(symbol) ≠ \(excluded))")?.conditions.first?.predicate == predicate
            case .integerAtLeast:
                guard value.hasPrefix("calculus-expansion "), predicate.expression == nil,
                      let symbol = predicate.symbol, symbol.wholeMatch(of: Reading.name) != nil,
                      let lower = predicate.value else { return false }
                return UInt64(lower.hasPrefix("-") ? String(lower.dropFirst()) : lower) != nil
            case .integerBelow: return false
            case .nonzero:
                guard let expression = predicate.expression, predicate.symbol == nil, predicate.value == nil else { return false }
                return Reading.conditionAnnotation(in: "1  (\(expression) ≠ 0)")?.conditions.count == 1
            }
        }
    }
}
