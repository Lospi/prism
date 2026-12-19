import Foundation

let arguments = CommandLine.arguments.dropFirst()
if arguments.first == "--bench" {
    try Bench.run(file: arguments.dropFirst().first)
} else {
    exit(Tests.run() ? 0 : 1)
}
