import Testing
@testable import Sangi

@Test func commaFormDoesNotStealArgumentSeparators() async throws {
    let resolver = Resolver()
    let expanded = await resolver.evaluate(.init("(x+1)^2, Expanded"))
    #expect(expanded.selected == .expanded)
    #expect(expanded.view?.text == "x² + 2x + 1")
    let longest = await resolver.evaluate(.init("1/(x^2-1), a partial fraction decomposition"))
    #expect(longest.selected == .partialFractions)
    let chained = await resolver.evaluate(.init("1 in to cm, decimal"))
    #expect(chained.selected == .decimal)
    #expect(chained.view?.text == "2.54 cm")
    let comparison = await resolver.evaluate(.init("2==2, number"))
    #expect(comparison.selected == .number)
    #expect(comparison.view?.text == "1")
    #expect(await resolver.evaluate(.init("2x+y=5, x-y=1, augmented rref")).selected == .augmentedRREF)
    #expect(await resolver.evaluate(.init("2024-02-29, date")).view?.text == "Thu, Feb 29, 2024")
    #expect(await resolver.evaluate(.init("42, base pi")).view?.text == resolver.evaluate(.init("42 as base pi")).view?.text)

    for source in ["f(1, expanded)", "[1,expanded]", "{1,expanded}", #""a, expanded""#,
                   #""a, expanded"#, "(1, expanded", "255, he", "5, cm", "42, base z"] {
        #expect(Reading.conversions(in: source).isEmpty, Comment(rawValue: source))
    }
    let conflict = await resolver.evaluate(.init("(x+1)^2 as factored, expanded"))
    #expect(conflict.status.info?.message == "Pick one: factored or expanded")
    #expect(Reading("(x+1)^2 as factored, expanded").diagnostic?.fix?.replacement == "")
    let matrix = await resolver.evaluate(.init("det([1,2;3,4])"))
    #expect(matrix.view?.text == "−2")
}

@Test func multiwordFormsRespectTopLevelGrammar() async throws {
    let resolver = Resolver()
    let vertex = await resolver.evaluate(.init("complete   the square on 2x^2+8x+7"))
    #expect(vertex.selected == .vertex)
    #expect(vertex.view?.text == "2(x + 2)² − 1")
    let division = await resolver.evaluate(.init("LONG DIVISION of (x^3+1)/(x^2+1)"))
    #expect(division.selected == .longDivision)
    #expect(division.metadata.conditions.count == 1)
    let distance = await resolver.evaluate(.init("DISTANCE FROM (0,0) TO (3,4)"))
    #expect(distance.view?.text == "5")
    let converted = await resolver.evaluate(.init("distance from [0 m,0 m] to [3 m,4 m] to cm"))
    #expect(converted.view?.text == "500 cm")
    #expect(Reading("2+(long division x)").writtenForm == nil)
    #expect(Reading(#""complete the square 2x^2+8x+7""#).writtenForm == nil)
    let sum = await resolver.evaluate(.init("Σ k^2, k=1..n"))
    #expect(sum.metadata.kind == .closedSum)
    #expect(sum.metadata.conditions.count == 1)
    let finite = await resolver.evaluate(.init("Σ k^2, k=1..3"))
    #expect(finite.view?.text == "14")
}

@Test func searchableHelpOnlyListsSupportedSignatures() async {
    let entries = HelpLibrary.search("")
    let functions = (LibraryEntry.entries + LibraryEntry.inverseOverloads).filter(\.shipped)
    let forms = Words.forms.filter(\.shipped)
    #expect(Set(entries.map(\.id)).count == entries.count)
    #expect(Set(entries.filter { $0.form == nil }.map(\.template)) == Set(functions.map(\.template)))
    #expect(Set(entries.compactMap(\.form)) == Set(forms.map(\.id)))
    #expect(entries.allSatisfy { !$0.example.isEmpty && $0.description.count <= 40 })
    let resolver = Resolver()
    for row in entries where row.form != nil {
        let result = await resolver.evaluate(.init(row.example))
        #expect(result.status.successful && result.view != nil, Comment(rawValue: row.example))
        if let form = row.form, form.isAngleScale {
            #expect(result.metadata.kind == .angle, Comment(rawValue: row.example))
        } else {
            #expect(result.selected == row.form, Comment(rawValue: row.example))
        }
    }
}

@Test func helpSearchUsesCanonicalReleasedNamesAndAliases() {
    #expect(HelpLibrary.search(" ChArPoLy ").map(\.template) == ["charpoly(matrix, variable)"])
    #expect(HelpLibrary.search("INVNorm").map(\.template) == ["norminv(p, mean, sd)"])
    #expect(HelpLibrary.search("least-squares fit").map(\.name) == ["linreg"])
    #expect(HelpLibrary.search("characteristic matrix").filter { $0.form == nil }.map(\.name) == ["charpoly"])
    #expect(HelpLibrary.search("complete the square").contains { $0.form == .vertex })
    #expect(HelpLibrary.search("Bézout").map(\.name) == HelpLibrary.search("bezout").map(\.name))
    #expect(HelpLibrary.search("no matching name xyz").isEmpty)
    #expect(HelpLibrary.search("samplecov").isEmpty)
}

@Test @MainActor func libraryQueryPreservesTheActiveCalculation() async {
    let model = BarModel()
    model.input = "1/3"
    await model.waitForEvaluation()
    model.select(.decimal)
    await model.waitForEvaluation()
    model.cycleHelp()
    model.cycleHelp()
    model.helpQuery = "invnorm"
    #expect(model.selectedHelpEntry?.name == "norminv")
    model.isComposing = true
    model.helpQuery = "charpoly"
    #expect(model.selectedHelpEntry?.name == "norminv")
    model.isComposing = false
    #expect(model.selectedHelpEntry?.name == "charpoly")
    model.escape {}
    #expect(model.helpPage == .basics)
    model.escape {}
    #expect(model.helpPage == nil)
    #expect(model.input == "1/3")
    #expect(model.shownForm == .decimal)
}

@Test @MainActor func wordedRepetendSharesExactMathAndAccessibility() async {
    let engine = Engine()
    for (source, expected) in [("0.1 repeating 6", "1 ∕ 6"), ("-.1 REPEATING 6", "−1 ∕ 6"),
                               ("0. repeating 03", "1 ∕ 33"), ("1 + 0.1 repeating 6 * 2", "4 ∕ 3"),
                               ("total([0.1 repeating 6, 0. repeating 3, 0.5])", "1"),
                               ("1 234.1 repeating 6", "7405 ∕ 6"), ("1,234.1 repeating 6", "7405 ∕ 6")] {
        #expect(await engine.evaluate(source).text == expected, Comment(rawValue: source))
    }
    let syntax = InputSyntax("0.1 repeating 6")
    #expect(syntax.nodes == [.number("0.1¯6")])
    #expect(syntax.spoken == "0.1, then 6 repeating")
    let capped = await engine.evaluate("0. repeating " + String(repeating: "3", count: 1_001))
    #expect(capped.isError && capped.message == "Use at most 1000 digits in a repeating decimal")
    let quoted = await engine.evaluate(#""0.1 repeating 6""#)
    #expect(quoted.text == #""0.1 repeating 6""#)
}
