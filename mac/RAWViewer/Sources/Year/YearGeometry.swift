import Foundation

/// A run of photos under one heading: a day, or a whole month while a filter is on.
struct YearSection: Equatable, Sendable {
    /// `August`, on the first section of a month.
    var monthTitle: String?
    /// `Saturday, 8 August`; `nil` when the month is the only heading.
    var dayTitle: String?
    var detail = ""
    /// `yyyy-MM`.
    var month: String
    var range: Range<Int>
}

/// Rows of equal height that fill the width, each photo in its own shape. Pure arithmetic over
/// all photos of the year, so the scroll bar is right from the start.
struct YearGeometry: Equatable {
    struct Row: Equatable {
        var range: Range<Int>
        var y: Double
        var height: Double
    }

    static let gap = 3.0, margin = 14.0, monthHeader = 46.0, dayHeader = 32.0, sectionGap = 14.0

    private(set) var frames: [CGRect] = []
    private(set) var rows: [Row] = []
    private(set) var rowOfItem: [Int] = []
    /// Top of each section, headings included.
    private(set) var sectionTops: [Double] = []
    private(set) var height = 0.0

    init() {}

    init(aspects: [Double], sections: [YearSection], width: Double, rowHeight: Double) {
        let available = max(100, width - 2 * Self.margin)
        frames.reserveCapacity(aspects.count)
        rowOfItem.reserveCapacity(aspects.count)
        var y = 4.0
        for section in sections {
            sectionTops.append(y)
            y += (section.monthTitle == nil ? 0 : Self.monthHeader) + (section.dayTitle == nil ? 0 : Self.dayHeader)
            var start = section.range.lowerBound
            while start < section.range.upperBound {
                var end = start, sum = 0.0
                while end < section.range.upperBound {
                    sum += aspects[end]
                    end += 1
                    if sum * rowHeight + Double(end - start - 1) * Self.gap >= available { break }
                }
                let fitting = (available - Double(end - start - 1) * Self.gap) / sum
                // The last row keeps its height instead of blowing up two photos to the full width.
                let height = min(rowHeight, fitting)
                var x = Self.margin
                for item in start..<end {
                    let itemWidth = aspects[item] * height
                    frames.append(CGRect(x: x, y: y, width: itemWidth, height: height))
                    rowOfItem.append(rows.count)
                    x += itemWidth + Self.gap
                }
                rows.append(Row(range: start..<end, y: y, height: height))
                y += height + Self.gap
                start = end
            }
            y += Self.sectionGap
        }
        height = y + 20
    }

    /// The items whose rows touch `top...bottom`.
    func items(from top: Double, to bottom: Double) -> Range<Int> {
        var low = 0, high = rows.count
        while low < high {
            let middle = (low + high) / 2
            if rows[middle].y + rows[middle].height < top { low = middle + 1 } else { high = middle }
        }
        var last = low
        while last < rows.count, rows[last].y <= bottom { last += 1 }
        guard low < last else { return 0..<0 }
        return rows[low].range.lowerBound..<rows[last - 1].range.upperBound
    }

    /// The sections whose headings or photos touch `top...bottom`.
    func sections(from top: Double, to bottom: Double) -> Range<Int> {
        let first = max(0, sectionTops.firstIndex { $0 > top }.map { $0 - 1 } ?? sectionTops.count - 1)
        let end = sectionTops.firstIndex { $0 > bottom } ?? sectionTops.count
        return first..<max(first, end)
    }

    func item(at point: CGPoint) -> Int? {
        items(from: point.y, to: point.y).first { frames[$0].contains(point) }
    }

    /// The photo above or below, nearest by its middle.
    func item(from item: Int, rows step: Int) -> Int {
        let target = rowOfItem[item] + step
        guard rows.indices.contains(target) else { return item }
        let x = frames[item].midX
        return rows[target].range.min { abs(frames[$0].midX - x) < abs(frames[$1].midX - x) } ?? item
    }
}
