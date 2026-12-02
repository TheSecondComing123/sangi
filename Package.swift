// swift-tools-version: 6.3
import PackageDescription

let vendorPrefix = "\(Context.packageDirectory)/.build/vendor/prefix"
let useVendor = Context.environment["SANGI_VENDOR"] == "1"

let package = Package(
    name: "Sangi",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "Sangi", dependencies: ["CQalc"],
            exclude: ["Resources/Icon"],
            resources: [.copy("Resources/constants.json")]
        ),
        // libqalculate is C++; this target exposes the two calls Sangi needs as plain C.
        .target(
            name: "CQalc",
            cxxSettings: [.unsafeFlags(["-isystem", useVendor ? "\(vendorPrefix)/include" : "/opt/homebrew/include"])],
            linkerSettings: useVendor ? [
                .unsafeFlags(["qalculate", "flint", "mpfr", "gmpxx", "gmp"].map { "\(vendorPrefix)/lib/lib\($0).a" }),
                .linkedLibrary("xml2"), .linkedLibrary("curl"), .linkedLibrary("iconv"),
            ] : [
                .unsafeFlags(["-L/opt/homebrew/lib"]),
                .linkedLibrary("qalculate"), .linkedLibrary("flint"), .linkedLibrary("gmp"), .linkedLibrary("mpfr"),
            ]
        ),
        .testTarget(name: "SangiTests", dependencies: ["Sangi"]),
    ],
    swiftLanguageModes: [.v6],
    cxxLanguageStandard: .cxx17
)
