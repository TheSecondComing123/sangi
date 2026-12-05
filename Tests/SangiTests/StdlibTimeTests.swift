import Foundation
import Synchronization
import Testing
@testable import Sangi

@Test func civilDateLeapDayIgnoresTimezone() async {
    // 2024-02-29 00:30 UTC is still Feb 28 at −05:00.
    let resolver = Resolver(engine: Engine(clock: { Date(timeIntervalSince1970: 1_709_166_600) }))
    let today = await resolver.evaluate(EvaluationInput("today"))
    #expect(today.metadata.kind == .date)
    #expect(today.view?.text == "Thu, Feb 29, 2024")
    let month = await resolver.evaluate(EvaluationInput("today + 30 days as ISO date"))
    #expect(month.view?.text == "2024-03-30")
    let leap = await resolver.evaluate(EvaluationInput("date(2000,2,28) + 1 day"))
    #expect(leap.view?.text == "Tue, Feb 29, 2000")
    let reform = await resolver.evaluate(EvaluationInput("date(1582,10,4) + 1 day as ISO date"))
    #expect(reform.view?.text == "1582-10-05")
}

@Test func invalidGregorianDatesAreRejected() async {
    let resolver = Resolver()
    for source in ["date(1900,2,29)", "date(2024,4,31)", "date(2024,13,1)", "date(2024,0,1)",
                   "date(2024,1,0)", "date(0,1,1)", "date(2024,1.5,2)", "date 2023-02-29",
                   "date 0001-01-01 - 1 day", "9999-12-31 as ISO date as weekday",
                   "year(date(9999,12,31) + 1 day)", "month(date(2024,2,29) + 1.5 days)",
                   "9999-12-31T23:59:59-01:00", "2024-02-29T12:00:60Z",
                   "2024-02-29T12:00:00-00:00",
                   "2024-02-29T12:00:00+05:60", "2024-02-29T12:00:00 America/New_York"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        if source.contains("as ISO date as weekday") {
            #expect(result.status.info?.code == "pick-one")
            #expect(result.view?.text == "Fri, Dec 31, 9999")
        } else {
            #expect(result.status.validity == .invalidInput, Comment(rawValue: source))
            #expect(result.view == nil, Comment(rawValue: source))
        }
    }
}

@Test func durationAndInstantDoNotConflateCalendarDays() async {
    let resolver = Resolver()
    let days = await resolver.evaluate(EvaluationInput("date 2024-03-09 - date 2024-03-10"))
    #expect(days.metadata.kind == .calendarDays)
    #expect(days.view?.text == "−1 day")
    let distance = await resolver.evaluate(EvaluationInput("days from 2024-03-10 to 2024-03-09"))
    #expect(distance.view?.text == "1 day")
    let elapsed = await resolver.evaluate(EvaluationInput("2024-03-10T12:00:00-04:00 - 2024-03-09T12:00:00-05:00"))
    #expect(elapsed.metadata.kind == .duration)
    #expect(elapsed.view?.text == "23:00:00")
    let shifted = await resolver.evaluate(EvaluationInput("2024-03-09T12:00:00-05:00 + 24 h to UTC"))
    #expect(shifted.view?.text == "2024-03-10T17:00:00Z")
    for source in ["date 2024-03-09 + 24 h", "date 2024-03-09 + 1.5 days",
                   "2024-03-09T12:00:00-05:00 + days(2024-03-09,2024-03-10)",
                   "timestamp(date 1970-01-01)", "1:60:00 duration", "(1/3) s as duration",
                   "19999999999999999999 days as duration", "0.000000001 ms as duration"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput, Comment(rawValue: source))
    }
}

@Test func fixedOffsetsAndDurationRoundTrip() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let instant = await resolver.evaluate(EvaluationInput("1969-12-31T18:59:59.999999999-05:00 to unix"))
    #expect(instant.view?.text == "−0.000000001")
    #expect(instant.view?.copyText == "-0.000000001")
    let utc = await resolver.view(FormRequest(.utc), of: instant)
    #expect(utc.view?.text == "1969-12-31T23:59:59.999999999Z")
    let offset = await resolver.view(FormRequest(.offset), of: utc)
    #expect(offset.view?.text == "1969-12-31T18:59:59.999999999-05:00")
    let epoch = await resolver.evaluate(EvaluationInput("epoch -0.000001 ms"))
    #expect(epoch.view?.text == utc.view?.text)

    let units = await resolver.evaluate(EvaluationInput("-1:30:00.5 duration to s"))
    #expect(units.view?.text == "−5400.5 s")
    let clock = await resolver.view(FormRequest(.duration), of: units)
    #expect(clock.view?.text == "−1:30:00.5")
    let nativeQuantity = await resolver.evaluate(EvaluationInput("(1/8) min as duration"))
    #expect(nativeQuantity.view?.text == "0:00:07.5")
    let fraction = await resolver.evaluate(EvaluationInput("0:00:01 duration to min"))
    #expect(fraction.view?.text == "1∕60 min")

    for result in [offset, units, clock] {
        let value = try #require(result.value)
        let snapshot = try #require(value.snapshot)
        let source = try #require(value.temporal?.source)
        let form = try #require(result.selected)
        let payload = ResultClipboard.Payload(v: 1, value: snapshot, conditions: [], fidelity: .exact,
                                              interpretation: .init(expression: source, degrees: false, caretIsXOR: false),
                                              form: form)
        let restored = try #require(await engine.replay(payload))
        #expect(restored.value?.temporal == value.temporal)
        let requested = try #require(AnswerForm(idOrLegacyAlias: form.rawValue))
        let shown = try #require(await engine.replay(payload, form: requested))
        #expect(shown.text == result.view?.text)
    }
}

@Test func isoShapedArithmeticStaysArithmetic() async {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let incomplete = "2026-12-5"
    let arithmetic = await resolver.evaluate(EvaluationInput(incomplete))
    #expect(arithmetic.metadata.kind == .integer)
    #expect(arithmetic.view?.text == "2009")
    #expect(await engine.evaluateLegacyCLI(incomplete).text == "2009")
    let input = "2024-03-01"
    let plain = await resolver.evaluate(EvaluationInput(input))
    #expect(plain.metadata.kind == .date)
    #expect(plain.view?.text == "Fri, Mar 1, 2024")
    let explicit = await resolver.evaluate(EvaluationInput(input, request: FormRequest(.isoDate)))
    #expect(explicit.metadata.kind == .date)
    #expect(explicit.view?.text == input)
    let written = await resolver.evaluate(EvaluationInput("(2024-03-01) + 1 day as ISO date"))
    #expect(written.view?.text == "2024-03-02")
    let quoted = await resolver.evaluate(EvaluationInput("'2024-03-10T01:30:00-05:00'"))
    #expect(quoted.status.successful)
    #expect(quoted.metadata.kind != .instant)
    #expect(await engine.evaluateLegacyCLI("date(2024,2,29) as exact").text == "Thu, Feb 29, 2024")
    #expect(await engine.evaluateLegacyCLI("date(2000+24,2,29)").text == "Thu, Feb 29, 2024")
    #expect(await engine.evaluateLegacyCLI("day(date(2024,2,29))").text == "29")
    #expect(await engine.evaluateLegacyCLI("today==today").text == "true")
    #expect(await engine.evaluateLegacyCLI("year(date(2024,2,29))+day(date(2024,2,29))").text == "2053")
    #expect(await engine.evaluateLegacyCLI("year(date(2024,2,29))year(date(2024,2,29))").text == "4096576")
    #expect(await engine.evaluateLegacyCLI("date(2024,2,29)=date(2024,2,29)").text == "true")
    let unit = await resolver.evaluate(EvaluationInput("3661 s"))
    #expect(unit.metadata.kind == .quantity)
    let fallback = await resolver.evaluate(EvaluationInput("10 m as duration"))
    #expect(fallback.metadata.kind == .quantity)
    #expect(fallback.status.info?.code == "form-not-applicable")
}

@Test func temporalBindingsAndViewsStayOffTheNativeLane() async throws {
    let nativeJobs = Mutex(0)
    let engine = Engine(observeNative: { _ in nativeJobs.withLock { $0 += 1 } })
    let resolver = Resolver(engine: engine)
    let start = await engine.evaluate("d = date(2024,2,29)", captureValue: true, previewAssignment: true, canonical: true)
    let date = try #require(start.value)
    let next = await engine.evaluate("d + 1 day", bindings: ["d": date])
    #expect(next.text == "Fri, Mar 1, 2024")
    #expect(next.references == ["d"])
    let increment = await engine.evaluate("+ 3 days", bindings: ["ans": date])
    #expect(increment.text == "Sun, Mar 3, 2024")
    let timestamp = await resolver.evaluate(EvaluationInput("2024-03-01T00:30:00+05:30"))
    let epoch = await resolver.view(FormRequest(.epoch), of: timestamp)
    #expect(epoch.view?.text == "1709233200")
    #expect(nativeJobs.withLock { $0 } == 0)

    let cancelled = Task { () -> Resolution in
        withUnsafeCurrentTask { $0?.cancel() }
        return await resolver.evaluate(EvaluationInput("today"))
    }
    #expect(await cancelled.value.status.request == .cancelled)
}

@Test func temporalCompletionUsesRetainedQuantityAndDuration() async {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let quantity = await resolver.evaluate(EvaluationInput("3661 s"))
    let durationSuggestion = await Completion.target(source: "3661 s", prefix: "dur").targets(of: quantity, using: engine)
    #expect(durationSuggestion.rows.map(\.insertion) == ["duration"])
    #expect(durationSuggestion.values.values.contains { $0.text == "1:01:01" })
    let clock = await resolver.evaluate(EvaluationInput("1:30:00 duration"))
    let unitSuggestion = await Completion.target(source: "1:30:00 duration", prefix: "mi").targets(of: clock, using: engine)
    #expect(unitSuggestion.rows.map(\.insertion) == ["min"])
    #expect(unitSuggestion.values["unit:min"]?.text == "90 min")
}


@Test func galleryClockDependentDatesKeepTheirReading() async {
    let engine = Engine(clock: { Date(timeIntervalSince1970: 1_796_428_800) })
    let resolver = Resolver(engine: engine)
    for source in ["days until 2026-12-25", "2026-12-25 - today"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == "20 days")
        #expect(result.slot == "Today is 2026-12-05 in UTC")
        let hours = await resolver.view(FormRequest(.calendarHours), of: result)
        #expect(hours.view?.text == "480 hours")
        #expect(hours.slot == result.slot)
    }
    let year = await resolver.evaluate(EvaluationInput("year(today)"))
    #expect(year.view?.text == "2026")
    #expect(year.slot == "Today is 2026-12-05 in UTC")
}
