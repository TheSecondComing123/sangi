import SwiftUI
import Testing
@testable import Sangi

@Test @MainActor func nondecimalTextStaysPlain() throws {
    let text = "0xDEAD"
    let answer = MathView(node: .number(text))
    let reference = Text(text).font(Theme.math(Theme.answerSize)).fixedSize()
    let actualImage = try #require(ImageRenderer(content: answer).cgImage)
    let referenceImage = try #require(ImageRenderer(content: reference).cgImage)
    #expect(actualImage.width == referenceImage.width && actualImage.height == referenceImage.height)
}

@Test @MainActor func spokenMathNamesItsStructure() {
    let difference = MathNode.add([
        .function("√", [.number("2")]),
        .multiply([.number("−2"), .power(.variable("x"), .number("3"))]),
        .divide(.number("1"), .number("3")),
    ])
    #expect(difference.spoken == "square root of 2, end root minus 2 times x to the power of 3 plus fraction 1 over 3, end fraction")
    #expect(MathNode.number("1.606938E−60").spoken == "1.606938 times ten to the power of minus 60")
    #expect(MathNode.number("0.¯476190").spoken == "0. 476190 repeating")
    #expect(MathNode.number("−3 ∕ 4").spoken == "minus 3 over 4")
}

@Test @MainActor func unitsAnswerKeepsItsRatio() async throws {
    let answer = await Engine().evaluate("5 km/h to m/s")
    let tree = try #require(answer.tree)
    #expect(tree.spoken.contains("m per s"), "\(tree.spoken)")
}
