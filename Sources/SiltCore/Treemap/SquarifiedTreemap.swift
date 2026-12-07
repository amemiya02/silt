import Foundation

public struct TreemapRect: Sendable, Hashable, Codable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var area: Double { width * height }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    public func contains(x px: Double, y py: Double) -> Bool {
        px >= x && px <= x + width && py >= y && py <= y + height
    }
}

public struct TreemapTile: Sendable, Hashable, Identifiable {
    public var id: UInt32 { nodeIndex }
    public let nodeIndex: UInt32
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let physicalBytes: UInt64
    public let logicalBytes: UInt64
    public let fractionOfParent: Double
    public let rect: TreemapRect
    public let depth: Int

    public init(
        nodeIndex: UInt32,
        name: String,
        path: String,
        isDirectory: Bool,
        physicalBytes: UInt64,
        logicalBytes: UInt64,
        fractionOfParent: Double,
        rect: TreemapRect,
        depth: Int
    ) {
        self.nodeIndex = nodeIndex
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.physicalBytes = physicalBytes
        self.logicalBytes = logicalBytes
        self.fractionOfParent = fractionOfParent
        self.rect = rect
        self.depth = depth
    }
}

/// Pure geometric Bruls–Huizing–van Wijk squarified treemap layout engine.
/// Operates directly on `ScanArena` off the main thread for smooth 120Hz Metal Canvas rendering.
public enum SquarifiedTreemapLayout {
    public static func compute(
        arena: ScanArena,
        rootNodeIndex: UInt32 = 0,
        bounds: TreemapRect,
        maxTiles: Int = 250,
        minTileDimension: Double = 3.0,
        padding: Double = 1.5
    ) -> [TreemapTile] {
        guard bounds.width > 1.0, bounds.height > 1.0 else { return [] }
        guard Int(rootNodeIndex) < arena.nodeCount else { return [] }

        let children = arena.childrenSortedByPhysicalSize(of: rootNodeIndex)
            .filter { arena.nodes[Int($0)].physicalBytes > 0 }

        guard !children.isEmpty else { return [] }

        let parentTotal = children.reduce(UInt64(0)) { $0 &+ arena.nodes[Int($1)].physicalBytes }
        guard parentTotal > 0 else { return [] }

        let capped = Array(children.prefix(maxTiles))
        let cappedTotal = capped.reduce(UInt64(0)) { $0 &+ arena.nodes[Int($1)].physicalBytes }
        guard cappedTotal > 0 else { return [] }

        let totalArea = bounds.width * bounds.height
        let scale = totalArea / Double(cappedTotal)

        struct WeightedItem {
            let nodeIndex: UInt32
            let area: Double
        }

        let weighted = capped.map { idx in
            WeightedItem(
                nodeIndex: idx,
                area: Double(arena.nodes[Int(idx)].physicalBytes) * scale
            )
        }

        var remainingRect = bounds
        var results: [TreemapTile] = []
        results.reserveCapacity(weighted.count)

        var row: [WeightedItem] = []
        var rowAreaSum: Double = 0.0

        func worstAspectRatio(rowAreas: [Double], sum: Double, shortSide: Double) -> Double {
            guard !rowAreas.isEmpty, sum > 0, shortSide > 0 else {
                return .greatestFiniteMagnitude
            }
            let s2 = shortSide * shortSide
            let sum2 = sum * sum
            var maxRatio = 0.0
            for a in rowAreas {
                guard a > 0 else { continue }
                let r1 = (s2 * a) / sum2
                let r2 = sum2 / (s2 * a)
                let ratio = max(r1, r2)
                if ratio > maxRatio {
                    maxRatio = ratio
                }
            }
            return maxRatio
        }

        func flushRow() {
            guard !row.isEmpty, rowAreaSum > 0 else { return }
            let horizontalSplit = remainingRect.width >= remainingRect.height
            let stripThickness = horizontalSplit
                ? (remainingRect.height > 0 ? rowAreaSum / remainingRect.height : 0)
                : (remainingRect.width > 0 ? rowAreaSum / remainingRect.width : 0)

            var offset = horizontalSplit ? remainingRect.y : remainingRect.x

            for item in row {
                let rawRect: TreemapRect
                if horizontalSplit {
                    let h = stripThickness > 0 ? item.area / stripThickness : 0
                    rawRect = TreemapRect(x: remainingRect.x, y: offset, width: stripThickness, height: h)
                    offset += h
                } else {
                    let w = stripThickness > 0 ? item.area / stripThickness : 0
                    rawRect = TreemapRect(x: offset, y: remainingRect.y, width: w, height: stripThickness)
                    offset += w
                }

                let inset = min(padding, rawRect.width * 0.15, rawRect.height * 0.15)
                let paddedRect = TreemapRect(
                    x: rawRect.x + inset * 0.5,
                    y: rawRect.y + inset * 0.5,
                    width: max(0, rawRect.width - inset),
                    height: max(0, rawRect.height - inset)
                )

                if paddedRect.width >= minTileDimension && paddedRect.height >= minTileDimension {
                    let node = arena.nodes[Int(item.nodeIndex)]
                    results.append(
                        TreemapTile(
                            nodeIndex: item.nodeIndex,
                            name: arena.name(of: item.nodeIndex),
                            path: arena.path(of: item.nodeIndex),
                            isDirectory: node.isDirectory,
                            physicalBytes: node.physicalBytes,
                            logicalBytes: node.logicalBytes,
                            fractionOfParent: Double(node.physicalBytes) / Double(parentTotal),
                            rect: paddedRect,
                            depth: 0
                        )
                    )
                }
            }

            if horizontalSplit {
                remainingRect = TreemapRect(
                    x: remainingRect.x + stripThickness,
                    y: remainingRect.y,
                    width: max(0, remainingRect.width - stripThickness),
                    height: remainingRect.height
                )
            } else {
                remainingRect = TreemapRect(
                    x: remainingRect.x,
                    y: remainingRect.y + stripThickness,
                    width: remainingRect.width,
                    height: max(0, remainingRect.height - stripThickness)
                )
            }

            row.removeAll(keepingCapacity: true)
            rowAreaSum = 0.0
        }

        for item in weighted {
            guard item.area > 0 else { continue }
            let shortSide = min(remainingRect.width, remainingRect.height)
            guard shortSide > 0 else { break }

            if row.isEmpty {
                row.append(item)
                rowAreaSum = item.area
                continue
            }

            let currentWorst = worstAspectRatio(
                rowAreas: row.map(\.area),
                sum: rowAreaSum,
                shortSide: shortSide
            )
            var candidateAreas = row.map(\.area)
            candidateAreas.append(item.area)
            let candidateWorst = worstAspectRatio(
                rowAreas: candidateAreas,
                sum: rowAreaSum + item.area,
                shortSide: shortSide
            )

            if candidateWorst <= currentWorst {
                row.append(item)
                rowAreaSum += item.area
            } else {
                flushRow()
                row.append(item)
                rowAreaSum = item.area
            }
        }

        flushRow()
        return results
    }
}
