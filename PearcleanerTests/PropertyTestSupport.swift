import XCTest

/// SplitMix64: small, fast and fully determined by its seed, so any failing
/// run can be replayed exactly.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

extension XCTestCase {
    /// The seed for a property. Fixed per property name so normal runs are
    /// repeatable; set AXO_PROPERTY_SEED to explore other inputs or to replay
    /// a seed printed by a failure.
    private func propertySeed(_ name: String) -> UInt64 {
        if let text = ProcessInfo.processInfo.environment["AXO_PROPERTY_SEED"], let seed = UInt64(text) {
            return seed
        }
        // FNV-1a, because String.hashValue changes between launches.
        return name.utf8.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }
    }

    /// Property test: `property` must hold for every generated input.
    ///
    /// On failure this reports the smallest failing input it saw and the seed
    /// that reproduces the run.
    func forAll<Input>(
        _ name: String,
        runs: Int = 500,
        generate: (inout SeededGenerator) -> Input,
        property: (Input) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let seed = propertySeed(name)
        var generator = SeededGenerator(seed: seed)
        var smallest: Input?
        var failures = 0
        for _ in 0..<runs {
            let input = generate(&generator)
            guard !property(input) else { continue }
            failures += 1
            if smallest.map({ String(reflecting: input).count < String(reflecting: $0).count }) ?? true {
                smallest = input
            }
        }
        if let smallest {
            XCTFail(
                "Property '\(name)' failed for \(failures) of \(runs) inputs. "
                    + "Smallest: \(String(reflecting: smallest)). Replay with AXO_PROPERTY_SEED=\(seed).",
                file: file, line: line)
        }
    }

    /// Differential test: `new` must behave like `old`, the trusted version,
    /// on every generated input. Intended changes go in `approved`, with a
    /// comment saying why, so they stay visible and reviewed.
    func assertSameBehaviour<Input, Output: Equatable>(
        _ name: String,
        runs: Int = 500,
        old: (Input) -> Output,
        new: (Input) -> Output,
        approved: (Input) -> Bool = { _ in false },
        generate: (inout SeededGenerator) -> Input,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        forAll(name, runs: runs, generate: generate, property: { approved($0) || old($0) == new($0) },
               file: file, line: line)
    }
}

/// Generators shared by property tests.
enum Generate {
    /// Text shaped like the names this app matches on: bundle identifiers,
    /// app names and file names, with the punctuation and non-ASCII letters
    /// that tend to break normalisation.
    static func nameLikeText(_ generator: inout SeededGenerator) -> String {
        let pieces = [
            "com", "apple", "Example", "App", "Helper", "v2", "10", "0", "x",
            ".", "-", "_", " ", "/", "(", ")", "+", "@", "",
            "é", "ß", "İ", "ǅ", "日本", "Ａ", "\u{301}", "🙂",
        ]
        let count = Int.random(in: 0...8, using: &generator)
        return (0..<count).map { _ in pieces.randomElement(using: &generator)! }.joined()
    }

    /// Version strings, mostly well-formed, as update feeds publish them.
    static func version(_ generator: inout SeededGenerator) -> String {
        let prefix = Bool.random(using: &generator) && Bool.random(using: &generator) ? "v" : ""
        let parts = (0..<Int.random(in: 1...4, using: &generator)).map { _ in
            ["0", "1", "2", "9", "10", "01", "100"].randomElement(using: &generator)!
        }
        let suffix = ["", "", "", "-beta", "-beta.2", "b1", "-rc1", "-alpha", ".dev3", "+build.5"]
            .randomElement(using: &generator)!
        return prefix + parts.joined(separator: ".") + suffix
    }
}
