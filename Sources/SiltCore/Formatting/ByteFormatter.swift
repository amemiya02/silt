import Foundation

public enum ByteFormatter {
    /// Formats byte counts in clean base-1000 macOS Finder/APFS units (e.g., `1.42 GB`, `64.0 KB`).
    public static func format(_ bytes: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        if bytes < 1000 {
            return "\(bytes) B"
        }
        var value = Double(bytes)
        var unitIndex = 0
        while value >= 1000.0 && unitIndex < units.count - 1 {
            value /= 1000.0
            unitIndex += 1
        }
        if value >= 100.0 {
            return String(format: "%.0f %@", value, units[unitIndex])
        } else if value >= 10.0 {
            return String(format: "%.1f %@", value, units[unitIndex])
        } else {
            return String(format: "%.2f %@", value, units[unitIndex])
        }
    }

    /// Parses human size literals like `50MB`, `1.5GB`, `512KiB`, `10G`, `1048576`.
    public static func parseSize(_ raw: String) -> UInt64? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return nil }

        var numStr = ""
        var unitStr = ""
        for ch in trimmed {
            if ch.isNumber || ch == "." {
                if !unitStr.isEmpty { return nil }
                numStr.append(ch)
            } else if !ch.isWhitespace {
                unitStr.append(ch)
            }
        }

        guard let value = Double(numStr), value >= 0 else { return nil }

        let multiplier: Double
        switch unitStr {
        case "", "B":
            multiplier = 1
        case "K", "KB":
            multiplier = 1_000
        case "KIB":
            multiplier = 1_024
        case "M", "MB":
            multiplier = 1_000_000
        case "MIB":
            multiplier = 1_048_576
        case "G", "GB":
            multiplier = 1_000_000_000
        case "GIB":
            multiplier = 1_073_741_824
        case "T", "TB":
            multiplier = 1_000_000_000_000
        case "TIB":
            multiplier = 1_099_511_627_776
        default:
            return nil
        }

        return UInt64(value * multiplier)
    }
}
