import ArgumentParser
import Foundation

extension PearCLI {
    struct Purge: ParsableCommand {
        static var configuration = CommandConfiguration(
            commandName: "purge",
            abstract: "Find rebuildable build folders in your projects and move them to Trash"
        )

        func run() throws {
            // Implemented on the project purge branch.
            throw ExitCode.failure
        }
    }
}
