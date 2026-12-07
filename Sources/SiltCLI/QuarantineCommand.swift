import ArgumentParser
import Foundation
import SiltCore

struct QuarantineCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "quarantine",
        abstract: "Inspect, restore, or permanently purge quarantined artifact batches.",
        subcommands: [
            QuarantineListCommand.self,
            QuarantineRestoreCommand.self,
            QuarantinePurgeCommand.self,
        ]
    )
}

struct QuarantineListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List quarantine batches stored in Silt's SQLite vault."
    )

    @Flag(name: .long, help: "Include already restored and purged historical batches.")
    var all: Bool = false

    @Option(name: .long, help: "Output format: human or json.")
    var format: OutputFormat = .human

    mutating func run() async throws {
        let store = try SiltStore()
        let batches = try await store.fetchQuarantineBatches(status: all ? nil : .active)

        if format == .json {
            try CLIStyle.printJSON(batches)
            return
        }

        if batches.isEmpty {
            print(CLIStyle.dim(all ? "No quarantine batches recorded." : "Quarantine vault is empty."))
            return
        }

        let formatter = ISO8601DateFormatter()
        let rows = batches.map { batch in
            [
                String(batch.batchID.prefix(12)),
                batch.status.uppercased(),
                "\(batch.itemCount)",
                ByteFormatter.format(batch.physicalBytesUInt64),
                formatter.string(from: batch.createdAt),
                batch.note ?? "",
            ]
        }
        CLIStyle.printTable(
            headers: ["BATCH ID", "STATUS", "ITEMS", "PHYSICAL", "CREATED", "NOTE"],
            rows: rows,
            rightAlignColumns: [2, 3]
        )
    }
}

struct QuarantineRestoreCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restore",
        abstract: "Atomically restore a quarantined batch back to its original filesystem paths."
    )

    @Argument(help: "Full batch ID or unambiguous prefix.")
    var id: String

    @Option(name: .long, help: "Output format: human or json.")
    var format: OutputFormat = .human

    mutating func run() async throws {
        let store = try SiltStore()
        let resolvedID = try await resolveBatchID(prefix: id, store: store)
        let manager = QuarantineManager(store: store)
        let summary = try await manager.restore(batchID: resolvedID)

        if format == .json {
            try CLIStyle.printJSON(summary)
            return
        }

        print(CLIStyle.green("Restored \(summary.itemsRestored) item(s) (\(ByteFormatter.format(summary.bytesRestored))) from batch \(summary.batchID)."))
    }
}

struct QuarantinePurgeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "purge",
        abstract: "Permanently unlink quarantined batches using throttled background unlinkat()."
    )

    @Argument(help: "Batch ID (or prefix) to purge. Omit when passing --all.")
    var id: String?

    @Flag(name: .long, help: "Purge all active quarantine batches.")
    var all: Bool = false

    @Option(name: .long, help: "Output format: human or json.")
    var format: OutputFormat = .human

    mutating func run() async throws {
        if id == nil && !all {
            throw ValidationError("Specify a batch <id> or pass --all.")
        }

        let store = try SiltStore()
        let manager = QuarantineManager(store: store)

        let batchIDs: [String]
        if all {
            batchIDs = try await store.fetchQuarantineBatches(status: .active).map(\.batchID)
        } else if let rawID = id {
            batchIDs = [try await resolveBatchID(prefix: rawID, store: store)]
        } else {
            batchIDs = []
        }

        var summaries: [PurgeBatchSummary] = []
        for batchID in batchIDs {
            let summary = try await manager.purge(batchID: batchID)
            summaries.append(summary)
        }

        if format == .json {
            try CLIStyle.printJSON(summaries)
            return
        }

        if summaries.isEmpty {
            print(CLIStyle.dim("No active quarantine batches to purge."))
            return
        }

        for s in summaries {
            print(CLIStyle.green("Purged batch \(String(s.batchID.prefix(12))): \(s.filesDeleted) files, \(s.dirsDeleted) dirs, \(ByteFormatter.format(s.bytesFreed)) freed."))
        }
    }
}

private func resolveBatchID(prefix: String, store: SiltStore) async throws -> String {
    let batches = try await store.fetchQuarantineBatches(status: nil)
    if let exact = batches.first(where: { $0.batchID == prefix }) {
        return exact.batchID
    }
    let matches = batches.filter { $0.batchID.hasPrefix(prefix) }
    if matches.count == 1 {
        return matches[0].batchID
    }
    if matches.count > 1 {
        throw ValidationError("Ambiguous batch prefix '\(prefix)' matches \(matches.count) batches.")
    }
    throw QuarantineError.batchNotFound(batchID: prefix)
}
