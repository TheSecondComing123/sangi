import Foundation

/// A day on the proleptic Gregorian calendar. Day zero is 1970-01-01.
struct CivilDate: Equatable, Sendable {
    private static let months = ["January", "February", "March", "April", "May", "June",
                                 "July", "August", "September", "October", "November", "December"]
    private static let weekdays = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    private static let starts = [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334, 365]
    private static let epoch = startOfYear(1970)
    private static let supportedDays = -epoch..<(startOfYear(10_000) - epoch)

    let day: Int

    init?(year: Int, month: Int, day: Int) {
        guard (1...9999).contains(year), (1...12).contains(month) else { return nil }
        let yearStart = Self.startOfYear(year)
        let monthStart = Self.startOfMonth(month, in: year)
        guard (1...(Self.startOfMonth(month + 1, in: year) - monthStart)).contains(day) else { return nil }
        self.day = yearStart + monthStart + day - 1 - Self.epoch
    }

    init?(day: Int) {
        guard Self.supportedDays.contains(day) else { return nil }
        self.day = day
    }

    init?(iso: Substring) {
        guard let match = iso.wholeMatch(of: Self.isoLiteral) else { return nil }
        self.init(year: Int(match.1)!, month: Int(match.2)!, day: Int(match.3)!)
    }

    static var isoLiteral: Regex<(Substring, Substring, Substring, Substring)> {
        /([0-9]{4})-([0-9]{2})-([0-9]{2})/
    }

    static func today(at now: Date) -> Self? {
        guard let day = Int(exactly: floor(now.timeIntervalSince1970 / 86_400)) else { return nil }
        return Self(day: day)
    }

    func adding(_ days: Int) -> Self? {
        let (sum, overflow) = day.addingReportingOverflow(days)
        return overflow ? nil : Self(day: sum)
    }

    private static func startOfYear(_ year: Int) -> Int {
        let n = year - 1
        return 365 * n + n / 4 - n / 100 + n / 400
    }

    private static func startOfMonth(_ month: Int, in year: Int) -> Int {
        let leap = year.isMultiple(of: 400) || year.isMultiple(of: 4) && !year.isMultiple(of: 100)
        return starts[month - 1] + (month > 2 && leap ? 1 : 0)
    }

    var components: (year: Int, month: Int, day: Int) {
        let ordinal = day + Self.epoch
        var low = 1
        var high = 10_000
        while high - low > 1 {
            let mid = (low + high) / 2
            if Self.startOfYear(mid) <= ordinal { low = mid }
            else { high = mid }
        }
        let inYear = ordinal - Self.startOfYear(low)
        let month = (1...12).last { Self.startOfMonth($0, in: low) <= inYear }!
        return (low, month, inYear - Self.startOfMonth(month, in: low) + 1)
    }

    private var weekdayIndex: Int { ((day + 4) % 7 + 7) % 7 }
    var weekday: String { Self.weekdays[weekdayIndex] }
    var weekdayNumber: Int { (weekdayIndex + 6) % 7 + 1 }

    var iso: String {
        let (year, month, day) = components
        return "\(Self.pad(year, to: 4))-\(Self.pad(month))-\(Self.pad(day))"
    }

    var formatted: String {
        let (year, month, day) = components
        return "\(weekday.prefix(3)), \(Self.months[month - 1].prefix(3)) \(day), \(year)"
    }

    var spoken: String {
        let (year, month, day) = components
        return "\(weekday), \(Self.months[month - 1]) \(day), \(year)"
    }

    static func pad(_ number: Int, to width: Int = 2) -> String {
        let digits = String(number)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}
