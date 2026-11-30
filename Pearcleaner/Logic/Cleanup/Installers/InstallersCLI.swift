import ArgumentParser
import Foundation

extension PearCLI {
    struct Installers: ParsableCommand {
        static var configuration = CommandConfiguration(
            commandName: "installers",
            abstract: "Find installer files (disk images, packages, installer archives) and move them to Trash"
        )

        func run() throws {
            // Implemented on the installer sweeper branch.
            throw ExitCode.failure
        }
    }
}
