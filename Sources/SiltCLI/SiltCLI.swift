import ArgumentParser
import Darwin
import Foundation
import SiltCore

@main
struct SiltCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "silt",
        abstract: "APFS disk space radar and developer artifact reclamation tool for macOS.",
        version: "0.1.0",
        subcommands: [
            ScanCommand.self,
            ReclaimCommand.self,
            QuarantineCommand.self,
            SnapshotsCommand.self,
            RulesCommand.self,
            DoctorCommand.self,
        ]
    )
}

enum OutputFormat: String, ExpressibleByArgument, CaseIterable, Sendable {
    case human
    case json
}

enum CLIStyle {
    static var colorEnabled: Bool {
        isatty(STDOUT_FILENO) != 0 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
    }

    static func bold(_ text: String) -> String { colorEnabled ? "\u{001B}[1m\(text)\u{001B}[0m" : text }
    static func dim(_ text: String) -> String { colorEnabled ? "\u{001B}[2m\(text)\u{001B}[0m" : text }
    static func green(_ text: String) -> String { colorEnabled ? "\u{001B}[32m\(text)\u{001B}[0m" : text }
    static func yellow(_ text: String) -> String { colorEnabled ? "\u{001B}[33m\(text)\u{001B}[0m" : text }
    static func red(_ text: String) -> String { colorEnabled ? "\u{001B}[31m\(text)\u{001B}[0m" : text }
    static func cyan(_ text: String) -> String { colorEnabled ? "\u{001B}[36m\(text)\u{001B}[0m" : text }

    static func riskTag(_ risk: RuleRisk) -> String {
        switch risk {
        case .safe: return green("SAFE")
        case .moderate: return yellow("MOD ")
        case .caution: return red("CAUT")
        }
    }

    static func printJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        if let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }

    static func printTable(headers: [String], rows: [[String]], rightAlignColumns: Set<Int> = []) {
        var widths = headers.map { visibleLength($0) }
        for row in rows {
            for (idx, cell) in row.enumerated() where idx < widths.count {
                widths[idx] = max(widths[idx], visibleLength(cell))
            }
        }

        func formatRow(_ cells: [String], isHeader: Bool) -> String {
            cells.enumerated().map { idx, cell in
                let width = idx < widths.count ? widths[idx] : visibleLength(cell)
                let padCount = max(0, width - visibleLength(cell))
                let padding = String(repeating: " ", count: padCount)
                let styled = isHeader ? bold(cell) : cell
                return rightAlignColumns.contains(idx) ? (padding + styled) : (styled + padding)
            }.joined(separator: "  ")
        }

        print(formatRow(headers, isHeader: true))
        let divider = widths.map { String(repeating: "─", count: $0) }.joined(separator: "──")
        print(dim(divider))
        for row in rows {
            print(formatRow(row, isHeader: false))
        }
    }

    static func visibleLength(_ text: String) -> Int {
        // Strip ANSI CSI sequences when computing display width
        var count = 0
        var inEscape = false
        for ch in text {
            if inEscape {
                if ch == "m" { inEscape = false }
                continue
            }
            if ch == "\u{001B}" {
                inEscape = true
                continue
            }
            count += 1
        }
        return count
    }

    static func abbreviateHome(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }
}
