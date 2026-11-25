import Testing
@testable import Sangi

@Test func answerForms() async {
    let engine = Engine()
    let exact = await engine.evaluate("sqrt(8) + 1/3")
    #expect(exact.tree?.latex == "2\\sqrt{2} + \\frac{1}{3}")
    #expect(exact.tree?.python == "2*math.sqrt(2) + 1/3")
    #expect(await engine.evaluate("1/7 + 1/3", form: .decimal).text == "0.¯476190")
    #expect(await engine.evaluate("sqrt(8) + 1/3", form: .decimal).approximate)
    #expect(await engine.evaluate("360").isInteger)
    for form in [AnswerForm.hex, .binary, .factors] {
        print(form.title, await engine.evaluate("360", form: form).text)
    }
    print("decimal", await engine.evaluate("sqrt(8) + 1/3", form: .decimal).text)
}
