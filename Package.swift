// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "Sangi",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(name: "Sangi", dependencies: ["CQalc"]),
        // libqalculate is C++; this target exposes the two calls Sangi needs as plain C.
        .target(
            name: "CQalc",
            cxxSettings: [.unsafeFlags(["-isystem", "/opt/homebrew/include"])],
            linkerSettings: [.unsafeFlags(["-L/opt/homebrew/lib"]), .linkedLibrary("qalculate"), .linkedLibrary("gmp")]
        ),
        .testTarget(name: "SangiTests", dependencies: ["Sangi"]),
    ],
    swiftLanguageModes: [.v6],
    cxxLanguageStandard: .cxx17
)
