import Security
import XCTest
@testable import Pearcleaner

final class HelperClientRequirementTests: XCTestCase {
    private func parses(_ requirement: String) -> Bool {
        var parsed: SecRequirement?
        return SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess && parsed != nil
    }

    /// The bug this pins: a team identifier starting with a digit made a
    /// rule macOS rejected, and the helper aborted on every connection.
    func testATeamIdentifierStartingWithADigitMakesAValidRule() throws {
        let requirement = try XCTUnwrap(AxoCleanerIdentity.helperClientRequirement(teamIdentifier: "4ABCDE1234"))

        XCTAssertTrue(parses(requirement), requirement)
        XCTAssertTrue(requirement.contains("\"4ABCDE1234\""))
        XCTAssertTrue(requirement.contains("\"\(AxoCleanerIdentity.bundleIdentifier)\""))
    }

    func testEveryTeamIdentifierMakesAValidRule() {
        let characters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        forAll("a team identifier always makes a rule macOS accepts", runs: 200, generate: { generator in
            String((0..<10).map { _ in characters.randomElement(using: &generator)! })
        }, property: { team in
            AxoCleanerIdentity.helperClientRequirement(teamIdentifier: team).map(self.parses) ?? false
        })
    }

    func testRefusesAnythingThatIsNotLettersAndDigits() {
        for team in ["", "ABC\" or anchor apple", "ABC DEF", "ÀBCDEFGHIJ", "ABC\nDEF"] {
            XCTAssertNil(AxoCleanerIdentity.helperClientRequirement(teamIdentifier: team), team)
        }
    }
}
