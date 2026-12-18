import Foundation

@main
struct PrefixLensMain {
    static func main() async {
        let code = await CLICommands.run(arguments: CommandLine.arguments)
        exit(code)
    }
}
