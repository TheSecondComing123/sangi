import Foundation

struct MathOptions: Equatable, Sendable {
    static let decimalRange = 0...30

    var degrees = false
    var decimalPlaces = 10
    var caretIsXOR = false
    var implicitMultiplication = true

    init(defaults: UserDefaults? = nil) {
        guard let defaults else { return }
        degrees = defaults.bool(forKey: "degrees")
        if let places = defaults.object(forKey: "decimalPlaces") as? Int, Self.decimalRange.contains(places) {
            decimalPlaces = places
        }
        caretIsXOR = defaults.bool(forKey: "caretIsXOR")
        implicitMultiplication = defaults.object(forKey: "implicitMultiplication") == nil || defaults.bool(forKey: "implicitMultiplication")
    }

    func save(to defaults: UserDefaults?) {
        defaults?.set(degrees, forKey: "degrees")
        defaults?.set(decimalPlaces, forKey: "decimalPlaces")
        defaults?.set(caretIsXOR, forKey: "caretIsXOR")
        defaults?.set(implicitMultiplication, forKey: "implicitMultiplication")
    }
}

enum ExactCopy: String, CaseIterable {
    case plain = "Plain text"
    case unicode = "Unicode"
}

enum CodeLanguage: String, CaseIterable, Codable {
    case python = "Python"
    case cpp = "C++"
    case swift = "Swift"
}

enum BarTextSize: Int, CaseIterable {
    case standard = 100, large = 125, larger = 150, largest = 200

    var label: String { self == .standard ? "Default" : "\(rawValue)%" }
    var scale: CGFloat { CGFloat(rawValue) / 100 }
}
