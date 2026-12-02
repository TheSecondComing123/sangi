import Foundation

struct MeasuredConstant: Decodable, Equatable, Sendable {
    let id: String
    let names: [String]
    let value: String
    let uncertainty: String
    let unit: String?
    let source: URL

    var nominal: String { quantity(value) }
    var uncertain: String { "(\(quantity("uncertainty(\(value),\(uncertainty),0)")))" }

    private func quantity(_ magnitude: String) -> String {
        unit.map { "\(magnitude)*(\($0))" } ?? magnitude
    }
}

enum MeasuredConstants {
    private final class ResourceAnchor: NSObject {}

    private struct Catalog: Decodable {
        let version: String
        let constants: [MeasuredConstant]
    }

    private static let catalog: Catalog? = {
        // The app ships the JSON in Resources. SwiftPM executables and test bundles
        // share the copied resource bundle next to the build products.
        let module = Bundle(for: ResourceAnchor.self)
        let products = module.bundleURL.deletingLastPathComponent()
        let nextToExecutable = module.executableURL?.deletingLastPathComponent()
        let bundled = [nextToExecutable, products].compactMap { $0 }.map {
            $0.appending(path: "Sangi_Sangi.bundle/constants.json")
        }
        let urls = [Bundle.main.url(forResource: "constants", withExtension: "json")].compactMap { $0 } + bundled
        for url in urls {
            if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(Catalog.self, from: data) {
                return decoded
            }
        }
        return nil
    }()

    static var version: String? { catalog?.version }

    static func constant(id: String) -> MeasuredConstant? {
        catalog?.constants.first { $0.id == id }
    }

    static func constant(named name: Substring) -> MeasuredConstant? {
        let phrase = Words.spelling(name)
        return catalog?.constants.first { $0.names.contains(phrase) }
    }
}

struct MeasurementEstimate: Decodable, Sendable {
    let id: String
    let uncertainty: String
    let copy: String

    var source: URL? { MeasuredConstants.constant(id: id)?.source }
    var version: String? { source == nil ? nil : MeasuredConstants.version }
}
