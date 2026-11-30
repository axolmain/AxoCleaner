import XCTest
@testable import Pearcleaner

/// Properties of the name normalisation and version ordering that file
/// matching and update checks are built on.
final class NamingPropertyTests: XCTestCase {
    func testPearFormatIsIdempotent() {
        forAll("pearFormat is idempotent", generate: Generate.nameLikeText) { text in
            text.pearFormat().pearFormat() == text.pearFormat()
        }
    }

    func testPearFormatNeverReturnsEmptyForNonEmptyInput() {
        // An empty key would match every path by substring.
        forAll("pearFormat keeps non-empty input non-empty", generate: Generate.nameLikeText) { text in
            text.isEmpty || !text.pearFormat().isEmpty
        }
    }

    func testPearFormatMatchesStraightforwardReference() {
        // The shipped version is hand-optimised; this is the obvious one.
        func reference(_ text: String) -> String {
            let kept = String(String.UnicodeScalarView(text.unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
            return kept.isEmpty ? text : kept.lowercased()
        }
        assertSameBehaviour("pearFormat matches reference", old: reference, new: { $0.pearFormat() },
                            generate: Generate.nameLikeText)
    }

    func testVersionComparisonIsReflexive() {
        forAll("version compare is reflexive", generate: Generate.version) { version in
            let order = UpdateVersionComparator.compare(installed: version, available: version)
            return order == nil || order == .orderedSame
        }
    }

    func testVersionComparisonIsAntisymmetric() {
        forAll("version compare is antisymmetric",
               generate: { (Generate.version(&$0), Generate.version(&$0)) }) { left, right in
            let forward = UpdateVersionComparator.compare(installed: left, available: right)
            let backward = UpdateVersionComparator.compare(installed: right, available: left)
            switch (forward, backward) {
            case (nil, nil), (.orderedSame, .orderedSame),
                 (.orderedAscending, .orderedDescending), (.orderedDescending, .orderedAscending):
                return true
            default:
                return false
            }
        }
    }
}
