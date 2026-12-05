import Foundation

enum HelpPage: String { case basics, library }

enum HelpLibrary {
    enum Area: String, CaseIterable {
        case algebra = "Algebra"
        case calculus = "Calculus"
        case matrices = "Matrices and vectors"
        case numbers = "Numbers"
        case trig = "Trigonometry and complex numbers"
        case statistics = "Statistics and probability"
        case units = "Units and time"
        case forms = "Answer forms"

        private static let categories: [Self: Set<Substring>] = [
            .algebra: Set("factor solve nsolve expand simplify together cancel apart coefficients collect quotient remainder divrem zeros interpolate domain condense".split(separator: " ")),
            .calculus: Set("integral integrate diff limit sum product taylor plot erf".split(separator: " ")),
            .matrices: Set("det rref transpose rank nullspace linsolve charpoly trace conjtranspose eig dot cross norm inverse-matrix inverse-matrix-modular".split(separator: " ")),
            .trig: Set("sin cos tan asin acos atan atan2 sinh cosh tanh re im arg conj cis i pi".split(separator: " ")),
            .statistics: Set("mean median stdev pstdev var pvar cov pcov linreg weightedmean percentile quantile normcdf normsf normpdf norminv binompmf binomcdf poissonpmf poissoncdf corr".split(separator: " ")),
            .units: Set("nounit date days distance hypot".split(separator: " ")),
        ]

        init(function: String) {
            self = Self.categories.first { $0.value.contains(function[...]) }?.key ?? .numbers
        }
    }

    struct Entry: Identifiable {
        let id: String
        let area: Area
        let name: String
        let template: String
        let description: String
        let example: String
        let form: FormID?
        fileprivate let searchText: String

        init(_ function: LibraryEntry) {
            id = "function:" + function.id
            area = Area(function: function.id)
            name = function.name
            template = function.template
            description = Self.shortened(function.description)
            example = function.example
            form = nil
            searchText = Self.normalized(([name, function.description] + function.aliases).joined(separator: " "))
        }

        init(_ word: FormWord) {
            id = "form:" + word.id.rawValue
            area = .forms
            name = word.label
            description = Self.shortened(word.description)
            example = HelpLibrary.example(for: word)
            template = example
            form = word.id
            searchText = Self.normalized(([name, word.canonical, word.description] + word.aliases).joined(separator: " "))
        }

        private static func shortened(_ description: String) -> String {
            guard description.count > 40 else { return description }
            let head = description.prefix(39)
            return (head.lastIndex(of: " ").map { String(head[..<$0]) } ?? String(head)) + "…"
        }

        static func normalized(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        }
    }

    static let entries = (
        (LibraryEntry.entries + LibraryEntry.inverseOverloads).filter(\.shipped).map(Entry.init) +
        Words.forms.filter(\.shipped).map(Entry.init)
    ).sorted {
        if $0.area != $1.area {
            return Area.allCases.firstIndex(of: $0.area)! < Area.allCases.firstIndex(of: $1.area)!
        }
        let left = $0.name.lowercased(), right = $1.name.lowercased()
        return left == right ? $0.id < $1.id : left < right
    }

    static func search(_ query: String) -> [Entry] {
        let terms = Entry.normalized(query.prefix(Reading.previewLimit).description).split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return entries }
        return entries.filter { entry in terms.allSatisfy { entry.searchText.contains($0) } }
    }

    private static func example(for word: FormWord) -> String {
        let source: String
        let spelling = word.canonical
        switch word.id {
        case .exact: source = "sqrt(8)"
        case .fraction, .decimal: source = "1/3"
        case .mixed: source = "11/8"
        case .continuedFraction: source = "355/113"
        case .percent: source = "1/8"
        case .scientific, .engineering: source = "12345"
        case .hex, .binary, .octal, .roman, .binaryWidth: source = "42"
        case .base: return "42 as base 3"
        case .factored: source = "x^2-1"
        case .expanded: source = "(x+1)^2"
        case .expandedTrig: source = "sin(2x)"
        case .powerReduced: source = "cos(x)^2"
        case .expandedLogs: source = "ln(2*pi)"
        case .condensed: source = "ln(2)+ln(3)"
        case .denested: source = "sqrt(5+2sqrt(6))"
        case .series: return "taylor(exp(x), x, 0, 3)"
        case .coefficients, .equation: source = "linreg([1,2,3],[2,4,6])"
        case .vertex: source = "2x^2+8x+7"
        case .horner: source = "x^3+2x^2+3x+4"
        case .collected: return "collect(x^2*y+x^2*z+x*y+1,x)"
        case .combined: source = "1/(x+1)+1/(x-1)"
        case .partialFractions: source = "1/(x^2-1)"
        case .longDivision: source = "(x^3+1)/(x^2+1)"
        case .rectangular, .polar, .exponential: source = "3+4i"
        case .radians, .turns: source = "90 deg"
        case .degrees: source = "pi/6 rad"
        case .dms: source = "12.5 deg"
        case .mixedUnits: return "5.25 ft as ft and in"
        case .boolean, .number: source = "2+2==4"
        case .rref: return "rref([1,2;2,4])"
        case .basis: return "nullspace([1,2;2,4])"
        case .residues: return "[1,1;1,0]^10 mod 7"
        case .solutions: return "linsolve([1,1;1,-1],[3,1])"
        case .augmentedRREF: source = "linsolve([1,1;1,-1],[3,1])"
        case .intervals: return "solve(x^2>=4,x)"
        case .inequality: source = "solve(x^2>=4,x)"
        case .congruence: return LibraryEntry.byName["crt"]!.example
        case .pair: source = LibraryEntry.byName["crt"]!.example
        case .bezout: return "egcd(30,12)"
        case .tuple: return "idivrem(-17,5)"
        case .list: return "divisors(12)"
        case .date: return "date(2024,2,29)"
        case .isoDate, .weekday: source = "date(2024,2,29)"
        case .weeksDays, .calendarHours: source = "2026-12-25 - 2026-12-05"
        case .duration: return "3661 s as duration"
        case .durationUnit: return "1:30:00 duration to min"
        case .utc, .offset, .epoch: source = "2024-03-10T01:30:00-05:00"
        case .code: source = "1/3"
        case .latex: source = "sqrt(8)"
        }
        return "\(source) as \(spelling)"
    }
}
