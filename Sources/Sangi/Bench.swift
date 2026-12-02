import AppKit
import CQalc
import QuartzCore

/// Release-build measurements use the real offscreen bar, field editor and render transaction.
@MainActor
enum Bench {
    private struct Sample: Encodable {
        let name: String
        let count: Int
        let median: Double
        let p95: Double
        let max: Double
        var nativeJobs: UInt64? = nil
        var flintMilliseconds: Double? = nil

        init(_ name: String, _ samples: [Double], nativeJobs: UInt64? = nil, flintMilliseconds: Double? = nil) {
            let sorted = samples.sorted()
            self.name = name
            count = sorted.count
            median = (sorted[(count - 1) / 2] + sorted[count / 2]) / 2
            p95 = sorted[Int(ceil(Double(count) * 0.95)) - 1]
            max = sorted[count - 1]
            self.nativeJobs = nativeJobs
            self.flintMilliseconds = flintMilliseconds
        }
    }

    private struct Failure: Error, CustomStringConvertible { let description: String }

    private final class Panel: BarPanel {
        override var canBecomeKey: Bool { false }
    }

    private static let offscreen = NSPoint(x: -20_000, y: -20_000)
    private static let trigger = "x/(x^2+5x+6)-2/(x^2+4x+4)"
    // The pinned rational matrix from the native eligibility probe.
    private static let matrix = "[" + (0..<10).map { row in
        (0..<10).map { column in
            if row == column { return "100" }
            let numerator = (row * row + row * column * column + 17 * column) % 17 - 8
            return "\(numerator)/\(1 + (17 * row + 19 * column) % 11)"
        }.joined(separator: ",")
    }.joined(separator: ";") + "]"

    static func main(_ arguments: ArraySlice<String>) -> Never {
        let names = ["summon", "typing", "metadata", "saturated-typing", "caps"]
        guard arguments.count == 1, let name = arguments.first, names.contains(name) else {
            FileHandle.standardError.write(Data("usage: Sangi --bench <\(names.joined(separator: "|"))>\n".utf8))
            exit(2)
        }
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.prohibited)
        Task {
            do {
                let samples = switch name {
                case "summon": try await summon()
                case "metadata": try await metadata()
                case "caps": try await caps()
                default: try await typing(saturated: name == "saturated-typing")
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                print(String(decoding: try encoder.encode(samples), as: UTF8.self))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("bench \(name): \(error)\n".utf8))
                exit(1)
            }
        }
        app.run()
        exit(1)
    }

    private static func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }

    private static func paint(_ panel: Panel, before: () -> Void = {}) async {
        await withCheckedContinuation { continuation in
            CATransaction.begin()
            CATransaction.setCompletionBlock { continuation.resume() }
            before()
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            CATransaction.commit()
        }
    }

    private static func summon() async throws -> [Sample] {
        let panel = Panel(model: BarModel())
        panel.alphaValue = 0
        panel.installBar()
        var scores: [Sample] = []
        for cold in [false, true] {
            var samples: [Double] = []
            for _ in 0..<20 {
                panel.orderOut(nil)
                try await Task.sleep(for: .milliseconds(16))
                if cold {
                    panel.makeFirstResponder(nil)
                    panel.contentViewController = nil
                }
                let start = now()
                await paint(panel) { panel.summon(at: offscreen) }
                samples.append(now() - start)
                guard panel.isVisible, !panel.isKeyWindow, !NSApp.isActive else {
                    throw Failure(description: "summon did not keep the offscreen panel visible and non-key")
                }
            }
            scores.append(Sample(cold ? "cold" : "warm", samples))
        }
        return scores
    }

    private static func typing(saturated: Bool) async throws -> [Sample] {
        let model = BarModel()
        let panel = Panel(model: model)
        panel.alphaValue = 0
        await paint(panel) { panel.summon(at: offscreen) }
        guard !panel.isKeyWindow, !NSApp.isActive, let editor = panel.focusInputEditor() else {
            throw Failure(description: "offscreen field editor unavailable")
        }
        editor.enabledTextCheckingTypes = 0
        editor.isContinuousSpellCheckingEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false

        let engine = Engine()
        _ = await engine.evaluate("0")
        let hold = saturated ? FlintHold(2) : nil
        let seeds = hold?.seedBothSlots() ?? []
        defer {
            hold?.release()
            for seed in seeds { seed.cancel() }
        }
        if let hold, await !hold.reached() { throw Failure(description: "two FLINT slots were not admitted") }
        var scores: [Sample] = []
        for (name, source, expected) in [
            ("numeric", "2+3", "5"),
            ("rational", "1/3+1/4", "7 ∕ 12"),
            ("conversion", "100 km/h to m/s", "27.7778 m/s"),
        ] {
            var samples: [Double] = []
            for _ in 0..<50 {
                editor.insertText("", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
                await model.waitForEvaluation()
                await paint(panel)
                let start = now()
                editor.insertText(source, replacementRange: NSRange(location: 0, length: 0))
                await model.waitForEvaluation()
                await paint(panel)
                guard model.shown.answer == expected, model.held == nil else {
                    throw Failure(description: "\(source) painted \(model.shown.answer)")
                }
                samples.append(now() - start)
            }
            scores.append(Sample(name, samples))
        }
        hold?.release()
        for seed in seeds { _ = await seed.value }
        return scores
    }

    private static func metadata() async throws -> [Sample] {
        let engine = Engine()
        var scores: [Sample] = []
        for (name, source) in [("integer", "360"), ("combined", trigger),
                               ("long-division", "(x^4+5x^3+6x^2)/(x^2-1)"), ("matrix", matrix),
                               ("intervals", "solve((x-1)/(x+2)<=0,x)")] {
            let answer = await engine.evaluate(source, captureValue: true, canonical: true)
            guard !answer.text.isEmpty && !answer.isError else {
                throw Failure(description: "metadata input failed: \(source)")
            }
            let before = qalc_flint_started()
            var samples: [Double] = []
            for _ in 0..<101 {
                let start = now()
                let code = Resolver.availableCode(for: answer, language: .python)
                let forms = Resolver.offers(for: answer, code: code)
                samples.append(now() - start)
                guard !forms.row.isEmpty else { throw Failure(description: "no forms for \(source)") }
            }
            scores.append(Sample(name, samples, nativeJobs: qalc_flint_started() - before))
        }
        return scores
    }

    private static func caps() async throws -> [Sample] {
        let engine = Engine()
        let powers = { (variable: String) in
            "(" + (0..<16).map { "\(variable)^\($0)" }.joined(separator: "+").replacingOccurrences(of: "\(variable)^0", with: "1") + ")"
        }
        let nested = (0..<23).reduce("x^2") { source, _ in "(x+\(source))^1" }
        // Dense elimination at the matrix boundary, with two distinct wide
        // denominators per row to exercise denominator clearing.
        let denseMatrix = "[" + (0..<32).map { row in
            (0..<32).map { column in
                let value = (row * row * 149 + row * column * column * 71 + column * 1051) % 4093 + 1
                let parity = (row + column) % 2
                return "\(value)/(2^500+\(11 + 2 * row + parity))"
            }.joined(separator: ",")
        }.joined(separator: ";") + "]"
        let characteristicMatrix = "[" + (0..<32).map { row in
            (0..<32).map { column in
                let offset = (row * row * 149 + row * column * column * 71 + column * 1051) % 4093
                let denominatorOffset = 19 + 2 * ((row + column) % 2)
                return "(2^511+\(offset))/(2^255+\(denominatorOffset))"
            }.joined(separator: ",")
        }.joined(separator: ";") + "]"
        let wideSpectrum = (0..<16).map { row in
            (0..<16).map { $0 == (row + 1) % 16 ? "2^254" : "0" }.joined(separator: ",")
        }.joined(separator: ";")
        let clusteredSpectrum = (0..<16).map { row in
            (0..<16).map { column in
                if column == row || column + 1 == row { return "1" }
                return row == 0 && column == 15 ? "1/2^250" : "0"
            }.joined(separator: ",")
        }.joined(separator: ";")
        // Nearby rationals with distinct wide denominators stress interpolation
        // at the point cap and close to the aggregate coordinate bit budget.
        let points = (0..<32).map { i in
            "(2^58+\(i))/(2^59+\(2 * i + 1)),(2^61+\(i * i * i))/(2^62+\(4 * i + 1))"
        }.joined(separator: ";")
        // A dense 512-bit matrix, congruent to the identity mod 2 so it is
        // invertible over the 512-bit composite modulus used by both probes.
        var seed: UInt64 = 31
        let modularMatrix = "[" + (0..<32).map { row in
            (0..<32).map { column in
                let chunks = (0..<8).map { chunk in
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let word = switch chunk {
                    case 0: seed | (1 << 63)
                    case 7: (seed & ~1) | (row == column ? 1 : 0)
                    default: seed
                    }
                    let hex = String(word, radix: 16)
                    return String(repeating: "0", count: 16 - hex.count) + hex
                }
                return "0x" + chunks.joined()
            }.joined(separator: ",")
        }.joined(separator: ";") + "]"
        let sumBody = (1...16).map { "(2^464+\($0 * $0 + 1))*k^\($0)" }.joined(separator: "+")
        let probes: [(String, String)] = [
            ("poly-nodes", "expand(x^2" + String(repeating: "+x", count: 508) + ")"),
            ("poly-depth", "expand(\(nested))"),
            ("poly-degree", "expand((x+1)^128)"),
            ("poly-horner", "(x+1)^128 as horner form"),
            ("poly-coefficients", "coefficients((x+1)^128,x)"),
            ("poly-interpolation", "interpolate([\(points)],x)"),
            ("inequality-wide-degree-16", "solve(x^16+(2^4094+25)*x+1>0,x)"),
            ("domain-32-guards", "domain(" + (1...32).map { "(1/(x-\($0)))^0" }.joined(separator: "+") + ",x)"),
            ("domain-clustered-nonreal-roots", "domain(" + (1...25).map {
                "((x-1)^16+\($0)/2^1000)^0"
            }.joined(separator: "*") + ",x)"),
            ("poly-terms", "expand(\(powers("x"))*\(powers("y")))"),
            ("poly-coefficient", "expand(\(String(repeating: "9", count: 1233))*x^2+1)"),
            ("poly-variables", "expand((w+x+y+z)^6)"),
            ("factor-60-digits", "factor(368265924740427185245819605693236444457792302212246418854441)"),
            ("factor-cofactor", "factor(3^646)"),
            ("prime-proof", "isprime(2^521-1)"),
            ("prime-size", "isprime(2^1023+1)"),
            ("adjacent-prime-proof", "prevprime(2^256)"),
            ("indexed-prime-cap", "nthprime(1000000)"),
            ("modular-binomial", "nCr(2000000,1000000) mod 1000000007"),
            ("modular-matrix-power", "\(modularMatrix)^\(UInt64.max) mod 2^511"),
            ("modular-matrix-inverse-power", "\(modularMatrix)^(-\(UInt64.max)) mod 2^511"),
            ("matrix", "det(identity(32))"),
            ("matrix-elimination", "rank(\(denseMatrix))"),
            ("characteristic-polynomial", "charpoly(\(characteristicMatrix))"),
            ("spectrum-wide", "eig([\(wideSpectrum)])"),
            ("spectrum-clustered", "eig([\(clusteredSpectrum)])"),
            ("linear-solve-elimination", "linsolve(\(denseMatrix),[" + Array(repeating: "0", count: 32).joined(separator: ",") + "])"),
            ("dataset", "total([" + Array(repeating: "1", count: 4096).joined(separator: ",") + "])"),
            ("finite-sum", "sum(x,1,10000,x)"),
            ("taylor-order-32", "taylor(exp(x+2*x^2+3*x^3)*cos(4*x+x^2)/(1-(x+3*x^2)/7),x,0,32)"),
            ("closed-sum-degree-16", "sum(\(sumBody),k=1..n)"),
            ("quadrature", "integral(exp(-x^2),0,1)"),
        ]
        _ = await engine.evaluate("0")
        var scores: [Sample] = []
        for (name, source) in probes {
            qalc_flint_reset_max_nanoseconds()
            let start = now()
            let spectrum = name.hasPrefix("spectrum-")
            let answer = spectrum ? await engine.evaluateRetaining(EvaluationInput(source)) : await engine.evaluate(source)
            let nativeTime = qalc_flint_max_nanoseconds()
            let modularMatrixPower = name.hasPrefix("modular-matrix-")
            let displayLimited = (name == "characteristic-polynomial" || modularMatrixPower) && nativeTime > 0 &&
                answer.message == "Answer is too large to display"
            let interpolationLimited = name == "poly-interpolation" && nativeTime > 0 &&
                answer.message == "Interpolation exceeds the exact algebra size limit"
            let calculus = name == "taylor-order-32" || name == "closed-sum-degree-16"
            if spectrum && (nativeTime == 0 || answer.retainedFidelity != .enclosure || answer.coverage != .complete) {
                throw Failure(description: "\(name) did not complete with certified enclosures")
            }
            if (name == "adjacent-prime-proof" || name == "indexed-prime-cap" || modularMatrixPower || calculus), nativeTime == 0 {
                throw Failure(description: "\(name) did not run in the FLINT worker")
            }
            guard displayLimited || interpolationLimited || !answer.isError && !answer.stopped && !answer.isBusy && !answer.text.isEmpty else {
                throw Failure(description: "\(name) failed: \(answer.message ?? "no answer")")
            }
            scores.append(Sample(name, [now() - start], flintMilliseconds: Double(nativeTime) / 1_000_000))
        }
        return scores
    }
}
