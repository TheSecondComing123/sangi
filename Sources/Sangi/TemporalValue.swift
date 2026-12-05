import Foundation

/// Fixed elapsed time, represented as exact nanoseconds. Durations are bounded
/// to Int64 seconds, leaving room for scaling and addition without overflow.
struct ElapsedDuration: Equatable, Sendable {
    static let second: Int128 = 1_000_000_000
    static let day = 86_400 * second
    private static let limit = Int128(Int64.max) * second
    let ticks: Int128

    init?(ticks: Int128) {
        guard (-Self.limit...Self.limit).contains(ticks) else { return nil }
        self.ticks = ticks
    }

    static func seconds(_ literal: Substring) -> Int128? {
        guard let match = literal.wholeMatch(of: /([+−-]?)([0-9]{1,20})(?:\.([0-9]{1,9}))?/) else { return nil }
        let whole = Int128(match.2)!
        let digits = match.3 ?? ""
        let fraction = Int128(digits + String(repeating: "0", count: 9 - digits.count))!
        let magnitude = whole * second + fraction
        return match.1 == "-" || match.1 == "−" ? -magnitude : magnitude
    }

    static func exactSeconds(_ source: Substring) -> Int128? {
        let literal = source.hasPrefix("(") && source.hasSuffix(")") ? source.dropFirst().dropLast() : source
        if let value = seconds(literal) { return value }
        guard let match = literal.wholeMatch(of: /([+−-]?)([0-9]{1,27})\s*[\/∕]\s*([0-9]{1,38})/),
              let denominator = Int128(match.3), denominator > 0 else { return nil }
        let numerator = Int128(match.2)! * second
        guard numerator.isMultiple(of: denominator) else { return nil }
        let magnitude = numerator / denominator
        return match.1 == "-" || match.1 == "−" ? -magnitude : magnitude
    }

    static func fraction(_ ticks: Int128) -> String {
        let digits = String(ticks % second + second).dropFirst()
        let trimmed = digits.reversed().drop(while: { $0 == "0" }).reversed()
        return trimmed.isEmpty ? "" : "." + String(trimmed)
    }

    static func decimal(_ ticks: Int128) -> String {
        let magnitude = abs(ticks)
        return (ticks < 0 ? "-" : "") + String(magnitude / second) + fraction(magnitude)
    }

    static var clockLiteral: Regex<(Substring, Substring, Substring, Substring, Substring)> {
        /([+−-]?)([0-9]{1,19}):([0-9]{2}):([0-9]{2}(?:\.[0-9]{1,9})?)/
    }

    init?(clock match: Regex<(Substring, Substring, Substring, Substring, Substring)>.Match) {
        let hours = Int128(match.2)!, minutes = Int128(match.3)!
        guard minutes < 60, let seconds = Self.seconds(match.4), seconds < 60 * Self.second else { return nil }
        let ticks = (hours * 3600 + minutes * 60) * Self.second + seconds
        self.init(ticks: match.1 == "-" || match.1 == "−" ? -ticks : ticks)
    }

    var clock: String {
        let seconds = abs(ticks) / Self.second
        let minutes = CivilDate.pad(Int(seconds / 60 % 60))
        let tail = CivilDate.pad(Int(seconds % 60)) + Self.fraction(abs(ticks))
        return (ticks < 0 ? "-" : "") + "\(seconds / 3600):\(minutes):\(tail)"
    }

    var spoken: String {
        let seconds = abs(ticks) / Self.second
        return (ticks < 0 ? "minus " : "") +
            "\(seconds / 3600) hours, \(seconds / 60 % 60) minutes, \(seconds % 60)\(Self.fraction(abs(ticks))) seconds"
    }

    enum Unit: String, Sendable, CaseIterable {
        case ms, s, min, h, day

        init?(word: Substring) {
            switch word.lowercased() {
            case "ms", "millisecond", "milliseconds": self = .ms
            case "s", "sec", "second", "seconds": self = .s
            case "min", "minute", "minutes": self = .min
            case "h", "hr", "hour", "hours": self = .h
            case "d", "day", "days": self = .day
            default: return nil
            }
        }

        var ticks: Int128 {
            switch self {
            case .ms: 1_000_000
            case .s: ElapsedDuration.second
            case .min: 60 * ElapsedDuration.second
            case .h: 3600 * ElapsedDuration.second
            case .day: ElapsedDuration.day
            }
        }

        func duration(scaled amount: Int128) -> ElapsedDuration? {
            if self == .ms {
                guard amount.isMultiple(of: 1000) else { return nil }
                return ElapsedDuration(ticks: amount / 1000)
            }
            let (value, overflow) = amount.multipliedReportingOverflow(by: ticks / ElapsedDuration.second)
            return overflow ? nil : ElapsedDuration(ticks: value)
        }

        func render(_ value: ElapsedDuration) -> (text: String, tree: MathNode, copy: String) {
            let divisor = ticks
            let magnitude = abs(value.ticks)
            // Units such as minutes can require a fraction to stay exact.
            let scaled = magnitude * ElapsedDuration.second
            let number: String
            let node: MathNode
            if scaled.isMultiple(of: divisor) {
                number = ElapsedDuration.decimal(scaled / divisor)
                node = .number(number)
            } else {
                var a = magnitude
                var b = divisor
                while b != 0 { (a, b) = (b, a % b) }
                let numerator = String(magnitude / a), denominator = String(divisor / a)
                number = "\(numerator)/\(denominator)"
                node = .divide(.number(numerator), .number(denominator))
            }
            let negative = value.ticks < 0
            let shown = (negative ? "−" : "") + number.replacingOccurrences(of: "/", with: "∕")
            let copy = (negative ? "-" : "") + (number.contains("/") ? "(\(number))" : number)
            return ("\(shown) \(rawValue)", .multiply([negative ? .negate(node) : node, .unit(rawValue)]), "\(copy) \(rawValue)")
        }
    }
}

struct FixedInstant: Equatable, Sendable {
    let ticks: Int128
    /// Minutes east of UTC. Preserve an authored nonzero offset for its view.
    let offset: Int

    init?(ticks: Int128, offset: Int = 0) {
        guard (-1439...1439).contains(offset), Self.parts(ticks) != nil,
              Self.parts(ticks + Int128(offset) * 60 * ElapsedDuration.second) != nil else { return nil }
        self.ticks = ticks
        self.offset = offset
    }

    init?(date: CivilDate, hour: Int, minute: Int, second: Int128, offset: Int) {
        guard (0...23).contains(hour), (0...59).contains(minute),
              (0..<(60 * ElapsedDuration.second)).contains(second), (-1439...1439).contains(offset) else { return nil }
        let local = Int128(date.day) * ElapsedDuration.day + Int128(hour * 3600 + minute * 60) * ElapsedDuration.second + second
        self.init(ticks: local - Int128(offset) * 60 * ElapsedDuration.second, offset: offset)
    }

    private static func parts(_ ticks: Int128) -> (CivilDate, Int128)? {
        let remainder = (ticks % ElapsedDuration.day + ElapsedDuration.day) % ElapsedDuration.day
        // Subtracting the time of day from an extreme value can overflow.
        let days = ticks / ElapsedDuration.day - (ticks % ElapsedDuration.day < 0 ? 1 : 0)
        guard let ordinal = Int(exactly: days), let date = CivilDate(day: ordinal) else { return nil }
        return (date, remainder)
    }

    static func speech(_ timestamp: String) -> String {
        let parts = timestamp.split(maxSplits: 1) { $0 == "T" || $0 == "t" }
        guard parts.count == 2, let date = CivilDate(iso: parts[0]) else { return timestamp }
        guard let zoneStart = parts[1].firstIndex(where: { "Zz+-".contains($0) }) else {
            return "\(date.spoken), \(parts[1])"
        }
        let time = parts[1][..<zoneStart]
        let offset = parts[1][zoneStart...].uppercased()
        let zone = offset == "Z" ? "UTC" : "UTC " + offset
        return "\(date.spoken), \(time), \(zone)"
    }

    func timestamp(atOffset offset: Int) -> String {
        let local = ticks + Int128(offset) * 60 * ElapsedDuration.second
        let (date, ticks) = Self.parts(local)!
        let seconds = Int(ticks / ElapsedDuration.second)
        let time = [seconds / 3600, seconds / 60 % 60, seconds % 60].map { CivilDate.pad($0) }.joined(separator: ":")
        let zone = offset == 0 ? "Z" : (offset < 0 ? "-" : "+") +
            CivilDate.pad(abs(offset) / 60) + ":" + CivilDate.pad(abs(offset) % 60)
        return "\(date.iso)T\(time)\(ElapsedDuration.fraction(ticks))\(zone)"
    }
}

enum TemporalValue: Equatable, Sendable {
    case date(CivilDate)
    case days(Int)
    case duration(ElapsedDuration, unit: ElapsedDuration.Unit? = nil)
    case instant(FixedInstant)

    var kind: ResultKind {
        switch self {
        case .date: .date
        case .days: .calendarDays
        case .duration: .duration
        case .instant: .instant
        }
    }

    var forms: [AnswerForm] {
        switch self {
        case .date: [.date, .isoDate, .weekday]
        case .days: [.exact, .weeksDays, .calendarHours]
        case .duration(_, let unit): unit == nil ? [.duration] : [.duration, .durationUnit]
        case .instant(let instant): instant.offset == 0 ? [.utc, .epoch] : [.utc, .offset, .epoch]
        }
    }

    var durationUnit: ElapsedDuration.Unit? {
        if case .duration(_, let unit) = self { return unit }
        return nil
    }

    func withUnit(_ unit: ElapsedDuration.Unit?) -> TemporalValue {
        if case .duration(let duration, _) = self, let unit { return .duration(duration, unit: unit) }
        return self
    }

    var source: String {
        switch self {
        case .date(let date): "date " + date.iso
        case .days(let days): "calendar days " + String(days)
        case .duration(let duration, let unit):
            duration.clock + " duration" + (unit.map { " to " + $0.rawValue } ?? "")
        case .instant(let instant): instant.timestamp(atOffset: instant.offset)
        }
    }

    static let snapshotPrefix = "sangi-time-v1 "

    func render(_ form: AnswerForm) -> (text: String, tree: MathNode, copy: String) {
        switch (self, form) {
        case (.date(let date), .isoDate): return Self.plain(date.iso, speech: date.spoken)
        case (.date(let date), .weekday): return Self.plain(date.weekday)
        case (.date(let date), _): return Self.plain(date.formatted, speech: date.spoken)
        case (.days(let days), .weeksDays):
            let count = abs(days)
            let parts = [(count / 7, "week"), (count % 7, "day")].filter { $0.0 != 0 }
            let units = parts.isEmpty ? "0 days" : parts.map { Self.count($0.0, unit: $0.1) }.joined(separator: " ")
            let text = if days >= 0 { units }
                else if parts.count == 1 { "-" + units }
                else { "-(" + parts.map { Self.count($0.0, unit: $0.1) }.joined(separator: " + ") + ")" }
            return Self.plain(text, copy: source + " as weeks and days")
        case (.days(let days), .calendarHours):
            return Self.plain(Self.count(days * 24, unit: "hour"), copy: source + " as calendar hours")
        case (.days(let days), _):
            let text = Self.count(days, unit: "day")
            let number = MathNode.number(String(abs(days)))
            let tree = MathNode.multiply([days < 0 ? .negate(number) : number, .unit(abs(days) == 1 ? "day" : "days")])
            return (text.replacingOccurrences(of: "-", with: "−"), tree, source)
        case (.duration(let duration, let unit?), .durationUnit): return unit.render(duration)
        case (.duration(let duration, _), _):
            return Self.plain(duration.clock, speech: duration.spoken, copy: duration.clock + " duration")
        case (.instant(let instant), .epoch): return Self.plain(ElapsedDuration.decimal(instant.ticks))
        case (.instant(let instant), _):
            let offset = form == .offset ? instant.offset : 0
            let timestamp = instant.timestamp(atOffset: offset)
            return Self.plain(timestamp, speech: FixedInstant.speech(timestamp), typographicMinus: false)
        }
    }

    var codeViews: [CodeLanguage: String] {
        guard case .days(let days) = self else { return [:] }
        return [.python: "datetime.timedelta(days=\(days))", .cpp: "std::chrono::days{\(days)}",
                .swift: "Duration.seconds(\(days * 86_400))"]
    }

    private static func count(_ number: Int, unit: String) -> String {
        "\(number) \(unit)\(abs(number) == 1 ? "" : "s")"
    }

    func copy(_ form: FormID, style: ExactCopy) -> String {
        let rendered = render(AnswerForm(idOrLegacyAlias: form.rawValue) ?? .exact).copy
        guard style == .unicode, kind == .duration || kind == .calendarDays else { return rendered }
        return rendered.replacingOccurrences(of: "-", with: "−").replacingOccurrences(of: "/", with: "∕")
    }

    private static func plain(_ value: String, speech: String? = nil, copy: String? = nil,
                              typographicMinus: Bool = true) -> (String, MathNode, String) {
        let text = typographicMinus && value.hasPrefix("-") ? "−" + value.dropFirst() : value
        return (text, .temporal(text, speech ?? text), copy ?? value)
    }
}
