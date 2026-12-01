import Foundation

struct SessionScope: Sendable {
    struct Definition: Sendable {
        let name: String
        let source: String
        let references: Set<String>
        let fixed: [String: EngineValue]
        var answer: Answer
    }

    var definitions: [Definition] = []
    var ans: EngineValue?

    var bindings: [String: EngineValue] {
        var values = Self.values(definitions)
        values["ans"] = ans
        return values
    }

    /// Recalculate affected definitions in dependency order. Publish the whole update on Return.
    func updating(_ name: String, source: String, answer: Answer, using engine: Engine, math: MathOptions,
                  captured: [String: EngineValue] = [:]) async -> [Definition]? {
        let prior = bindings
        var references = answer.references
        if Reading.usesLeadingOperator(source) { references.insert("ans") }
        var fixed = prior.filter { ($0.key == name || $0.key == "ans") && references.contains($0.key) }
        fixed.merge(captured) { current, _ in current }
        let definition = Definition(name: name, source: source, references: references.subtracting(fixed.keys).subtracting([name, "ans"]),
                                    fixed: fixed, answer: answer)
        var updated = definitions
        if let index = updated.firstIndex(where: { $0.name == name }) { updated[index] = definition }
        else { updated.append(definition) }

        var affected: Set<String> = [name]
        var previousCount = 0
        while affected.count != previousCount {
            previousCount = affected.count
            for item in updated where !item.references.isDisjoint(with: affected) {
                affected.insert(item.name)
            }
        }
        affected.remove(name)
        guard definition.references.isDisjoint(with: affected) else { return nil }
        while !affected.isEmpty {
            guard let i = updated.firstIndex(where: { affected.contains($0.name) && $0.references.isDisjoint(with: affected) }) else {
                return nil
            }
            var item = updated[i]
            var values = Self.values(updated)
            values[item.name] = nil
            values.merge(item.fixed) { _, fixed in fixed }
            let result = await engine.evaluate(item.source, bindings: values, captureValue: true, math: math)
            guard !Task.isCancelled, result.value != nil,
                  result.message.flatMap({ Status.from($0, isError: result.isError) })?.isError != true else { return nil }
            item.answer = result
            updated[i] = item
            affected.remove(item.name)
        }
        return updated
    }

    private static func values(_ definitions: [Definition]) -> [String: EngineValue] {
        Dictionary(uniqueKeysWithValues: definitions.compactMap { item in item.answer.value.map { (item.name, $0) } })
    }
}
