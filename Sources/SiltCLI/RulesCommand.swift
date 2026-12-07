import ArgumentParser
import Foundation
import SiltCore

struct RulesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rules",
        abstract: "List or validate declarative YAML reclamation rule packs.",
        subcommands: [
            RulesListCommand.self,
            RulesValidateCommand.self,
        ]
    )
}

struct RulesListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List all active bundled and custom YAML rules."
    )

    @Option(name: .long, help: "Output format: human or json.")
    var format: OutputFormat = .human

    mutating func run() async throws {
        let rules = try RuleLoader.loadAllRules()

        if format == .json {
            try CLIStyle.printJSON(rules)
            return
        }

        print(CLIStyle.bold("Loaded Silt Rules (\(rules.count))"))
        let rows = rules.map { rule in
            [
                rule.id,
                CLIStyle.riskTag(rule.risk),
                rule.ecosystem,
                rule.category.rawValue,
                "\(rule.defaultStaleDays)d",
                rule.reclaimMethod.rawValue,
            ]
        }
        CLIStyle.printTable(
            headers: ["RULE ID", "RISK", "ECOSYSTEM", "CATEGORY", "STALE", "METHOD"],
            rows: rows,
            rightAlignColumns: [4]
        )
    }
}

struct RulesValidateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "validate",
        abstract: "Validate YAML rule files against Silt's schema and command safety allowlist."
    )

    @Argument(help: "Optional path to a YAML rule file or directory. Defaults to bundled Rules/ directory.")
    var path: String?

    @Option(name: .long, help: "Output format: human or json.")
    var format: OutputFormat = .human

    mutating func run() async throws {
        let target: String
        if let path {
            target = (path as NSString).expandingTildeInPath
        } else if let bundled = RuleLoader.locateBundledRulesDirectory() {
            target = bundled
        } else {
            throw ValidationError("Could not locate bundled Rules/ directory. Provide a path explicitly.")
        }

        let report = RuleLoader.validate(path: target)

        if format == .json {
            try CLIStyle.printJSON(report)
            if !report.isValid {
                throw ExitCode(1)
            }
            return
        }

        if report.isValid {
            print(CLIStyle.green("OK: Validated \(report.rulesValidated) rules across \(report.filesChecked) file(s) in \(target)."))
        } else {
            print(CLIStyle.red("FAILED: Found \(report.issues.count) issue(s) across \(report.filesChecked) file(s):"))
            for issue in report.issues {
                let idLabel = issue.ruleID.map { " [\($0)]" } ?? ""
                print("  • \(issue.sourceFile)\(idLabel): \(issue.message)")
            }
            throw ExitCode(1)
        }
    }
}
