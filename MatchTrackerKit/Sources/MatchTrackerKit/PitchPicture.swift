import Foundation
import CoreGraphics

// MARK: - Pitch coordinates

/// A place on the pitch as the player sees it: `across` runs 0 (left touchline) to 1 (right),
/// `up` runs 0 (own goal line) to 1 (the goal being attacked).
public struct PitchPoint: Hashable, Codable, Sendable {
    public var across: Double
    public var up: Double

    public init(across: Double, up: Double) {
        self.across = across
        self.up = up
    }

    /// A point on the analysis's portrait pitch (x left to right, y 1 = attacking end).
    public init(_ portrait: CGPoint) { self.init(across: Double(portrait.x), up: Double(portrait.y)) }

    public init(_ sample: PitchSample) { self.init(across: sample.x, up: sample.y) }
}

/// The pitch's real dimensions, so markings are drawn to scale.
public struct PitchSize: Hashable, Codable, Sendable {
    public var lengthMeters: Double
    public var widthMeters: Double

    public init(lengthMeters: Double, widthMeters: Double) {
        self.lengthMeters = lengthMeters
        self.widthMeters = widthMeters
    }

    public init(_ rectangle: OrientedRectangle) {
        self.init(lengthMeters: rectangle.lengthMeters, widthMeters: rectangle.widthMeters)
    }

    public static let standard = PitchSize(lengthMeters: 105, widthMeters: 68)

    /// Width over length, held to shapes a pitch can actually have.
    public var aspectRatio: Double {
        guard lengthMeters > 0, widthMeters > 0 else { return 68.0 / 105 }
        return min(max(widthMeters / lengthMeters, 0.45), 0.95)
    }

    /// 1 on a full-size pitch, where the laws fix the markings in meters. Smaller pitches shrink
    /// their boxes and circle with them.
    public var markingScale: Double {
        if lengthMeters >= 90, widthMeters >= 45 { return 1 }
        return min(1, max(0.25, min(lengthMeters / 105, widthMeters / 68)))
    }
}

// MARK: - Heat

/// How long the player spent in each part of the pitch, attacking up. Row 0 is the attacking end,
/// so the grid reads like the picture.
public struct PitchHeat: Hashable, Codable, Sendable {
    public let columns: Int   // across
    public let rows: Int      // attacking end first
    public let values: [Float]

    public init(columns: Int, rows: Int, values: [Float]) {
        precondition(columns > 0 && rows > 0 && values.count == columns * rows)
        self.columns = columns
        self.rows = rows
        self.values = values
    }

    public static let empty = PitchHeat(columns: 1, rows: 1, values: [0])

    /// Roughly two-meter cells on a full pitch, for heat built up a fix at a time.
    public static let defaultColumns = 34
    public static let defaultRows = 52

    public var isEmpty: Bool { !values.contains { $0 > 0 } }

    /// The analysis's own heat.
    public init(_ analytics: MatchAnalytics) {
        self.init(portrait: analytics.heat, columns: analytics.heatColumns, rows: analytics.heatRows)
    }

    /// The thumbnail stored with every match (`MatchDigest.heat`), or a season of them averaged.
    public init(digestHeat: [Float]) {
        self.init(portrait: digestHeat, columns: PortraitHeat.thumbnailColumns, rows: PortraitHeat.thumbnailRows)
    }

    /// Empty, rather than garbled, if the grid isn't the expected size.
    private init(portrait: [Float], columns: Int, rows: Int) {
        if portrait.count == columns * rows {
            self.init(columns: columns, rows: rows, values: portrait)
        } else {
            self = .empty
        }
    }

    /// Time-weighted points.
    public init(samples: [(point: PitchPoint, seconds: Double)],
                columns: Int = PitchHeat.defaultColumns, rows: Int = PitchHeat.defaultRows) {
        var accumulator = Accumulator(columns: columns, rows: rows)
        for sample in samples { accumulator.add(sample.point, seconds: sample.seconds) }
        self = accumulator.heat
    }

    /// Builds heat up a fix at a time. Each fix is spread over its four nearest cells, so nothing
    /// depends on which side of a cell edge it happened to land.
    public struct Accumulator: Sendable {
        private let columns: Int
        private let rows: Int
        private var values: [Float]

        public init(columns: Int = PitchHeat.defaultColumns, rows: Int = PitchHeat.defaultRows) {
            self.columns = columns
            self.rows = rows
            values = [Float](repeating: 0, count: columns * rows)
        }

        public mutating func add(_ point: PitchPoint, seconds: Double) {
            guard seconds > 0, point.across.isFinite, point.up.isFinite else { return }
            let x = min(max(point.across, 0), 1) * Double(columns) - 0.5
            let y = (1 - min(max(point.up, 0), 1)) * Double(rows) - 0.5
            let column = Int(x.rounded(.down)), row = Int(y.rounded(.down))
            let fractionX = Float(x - Double(column)), fractionY = Float(y - Double(row))
            for (rowOffset, weightY) in [(0, 1 - fractionY), (1, fractionY)] {
                for (columnOffset, weightX) in [(0, 1 - fractionX), (1, fractionX)] {
                    let targetRow = min(max(row + rowOffset, 0), rows - 1)
                    let targetColumn = min(max(column + columnOffset, 0), columns - 1)
                    values[targetRow * columns + targetColumn] += Float(seconds) * weightX * weightY
                }
            }
        }

        public var heat: PitchHeat { PitchHeat(columns: columns, rows: rows, values: values) }
    }

    /// A match's heat as it was built up, in `steps` pictures. The last is exactly the whole match.
    public static func buildUp(_ analytics: MatchAnalytics, steps: Int) -> [PitchHeat] {
        let whole = PitchHeat(analytics)
        let cells = analytics.pitchPath.filter(\.onPitch).map { sample in
            let column = min(max(Int(sample.x * Double(whole.columns)), 0), whole.columns - 1)
            let row = min(max(Int((1 - sample.y) * Double(whole.rows)), 0), whole.rows - 1)
            return row * whole.columns + column
        }
        guard !whole.isEmpty, steps > 1, cells.count >= steps else { return [whole] }
        var visits = [Float](repeating: 0, count: whole.values.count)
        for cell in cells { visits[cell] += 1 }

        var seen = [Float](repeating: 0, count: whole.values.count)
        var pictures: [PitchHeat] = []
        for (index, cell) in cells.enumerated() {
            seen[cell] += 1
            guard pictures.count < steps - 1, (index + 1) * steps >= (pictures.count + 1) * cells.count else { continue }
            pictures.append(PitchHeat(columns: whole.columns, rows: whole.rows, values: whole.values.indices.map {
                visits[$0] > 0 ? whole.values[$0] * seen[$0] / visits[$0] : 0
            }))
        }
        return pictures + [whole]
    }

    /// The time-weighted middle of it all.
    public var average: PitchPoint? {
        var total = 0.0, across = 0.0, up = 0.0
        for row in 0..<rows {
            for column in 0..<columns {
                let value = Double(values[row * columns + column])
                total += value
                across += value * (Double(column) + 0.5) / Double(columns)
                up += value * (1 - (Double(row) + 0.5) / Double(rows))
            }
        }
        guard total > 0 else { return nil }
        return PitchPoint(across: across / total, up: up / total)
    }

    /// Share of time in each ninth, indexed `[third][lane]`: own goal to attacking goal, left to
    /// right. Cells straddling a boundary are split between the ninths either side of it.
    var zoneShares: [[Double]] {
        var zones = [[Double]](repeating: [0, 0, 0], count: 3)
        for row in 0..<rows {
            let rowSplit = Self.split(index: rows - 1 - row, count: rows)
            for column in 0..<columns {
                let value = Double(values[row * columns + column])
                guard value > 0 else { continue }
                let columnSplit = Self.split(index: column, count: columns)
                for third in 0..<3 {
                    for lane in 0..<3 { zones[third][lane] += value * rowSplit[third] * columnSplit[lane] }
                }
            }
        }
        let total = zones.joined().reduce(0, +)
        return total > 0 ? zones.map { $0.map { $0 / total } } : zones
    }

    private static func split(index: Int, count: Int) -> [Double] {
        let lower = Double(index) / Double(count), upper = Double(index + 1) / Double(count)
        return (0..<3).map { band in
            max(0, min(upper, Double(band + 1) / 3) - max(lower, Double(band) / 3)) / (upper - lower)
        }
    }
}

// MARK: - The picture, said out loud

/// The one sentence a pitch picture says to VoiceOver.
public enum PitchSentence {
    /// - Parameter directionIsKnown: When false, nothing is said about attacking or defending, or
    ///   about left or right, because either could be back to front.
    public static func describe(_ heat: PitchHeat, directionIsKnown: Bool = true,
                                goals: Int = 0, assists: Int = 0) -> String {
        guard !heat.isEmpty else { return String(localized: "No positions recorded.", bundle: .module) }
        let zones = heat.zoneShares
        var sentence = directionIsKnown ? directed(zones) : undirected(zones)
        let moments = [goals > 0 ? count(goals, "goal") : nil,
                       assists > 0 ? count(assists, "assist") : nil].compactMap { $0 }
        if !moments.isEmpty { sentence += String(localized: "; \(moments.joined(separator: String(localized: " and ", bundle: .module))) marked", bundle: .module) }
        return sentence + "."
    }

    private static func thirds(_ zones: [[Double]]) -> [Double] { zones.map { $0.reduce(0, +) } }
    private static func lanes(_ zones: [[Double]]) -> [Double] {
        (0..<3).map { lane in zones.reduce(0) { $0 + $1[lane] } }
    }

    private static func directed(_ zones: [[Double]]) -> String {
        // Say the third that adds something: the attacking one, unless this was a defender's day.
        let thirds = thirds(zones)
        let isAttacking = thirds[2] >= thirds[0]
        let share = fraction(isAttacking ? thirds[2] : thirds[0])
        return isAttacking
            ? String(localized: "\(whereabouts(zones)); \(share) of the time in the attacking third", bundle: .module)
            : String(localized: "\(whereabouts(zones)); \(share) of the time in the defensive third", bundle: .module)
    }

    private static func undirected(_ zones: [[Double]]) -> String {
        if zones[1][1] >= 0.35 { return String(localized: "Mostly central midfield", bundle: .module) }
        let thirds = thirds(zones), lanes = lanes(zones)
        if thirds[1] >= 0.5 { return String(localized: "Mostly midfield", bundle: .module) }
        if max(thirds[0], thirds[2]) >= 0.5 { return String(localized: "Mostly toward one end", bundle: .module) }
        if max(lanes[0], lanes[2]) >= 0.5 { return String(localized: "Mostly along one side", bundle: .module) }
        return String(localized: "All over the pitch", bundle: .module)
    }

    private static func whereabouts(_ zones: [[Double]]) -> String {
        var best = (third: 1, lane: 1, share: -1.0)
        for third in 0..<3 {
            for lane in 0..<3 where zones[third][lane] > best.share { best = (third, lane, zones[third][lane]) }
        }
        let names = [[String(localized: "left back", bundle: .module), String(localized: "central defense", bundle: .module), String(localized: "right back", bundle: .module)],
                     [String(localized: "left midfield", bundle: .module), String(localized: "central midfield", bundle: .module), String(localized: "right midfield", bundle: .module)],
                     [String(localized: "the left wing", bundle: .module), String(localized: "up front through the middle", bundle: .module), String(localized: "the right wing", bundle: .module)]]
        let name = names[best.third][best.lane]
        if best.share >= 0.35 { return String(localized: "Mostly \(name)", bundle: .module) }
        if thirds(zones)[best.third] >= 0.5 {
            return [String(localized: "Mostly defense", bundle: .module), String(localized: "Mostly midfield", bundle: .module),
                    String(localized: "Mostly up front", bundle: .module)][best.third]
        }
        if best.lane != 1, lanes(zones)[best.lane] >= 0.5 {
            return best.lane == 0 ? String(localized: "Up and down the left", bundle: .module)
                : String(localized: "Up and down the right", bundle: .module)
        }
        return String(localized: "All over the pitch, most often \(name)", bundle: .module)
    }

    /// Words a person would use. Deliberately coarse: GPS doesn't know better than this.
    static func fraction(_ share: Double) -> String {
        switch share {
        case ..<0.03: return String(localized: "hardly any", bundle: .module)
        case ..<0.15: return String(localized: "about a tenth", bundle: .module)
        case ..<0.225: return String(localized: "a fifth", bundle: .module)
        case ..<0.29: return String(localized: "a quarter", bundle: .module)
        case ..<0.415: return String(localized: "a third", bundle: .module)
        case ..<0.585: return String(localized: "half", bundle: .module)
        case ..<0.71: return String(localized: "two thirds", bundle: .module)
        case ..<0.85: return String(localized: "three quarters", bundle: .module)
        default: return String(localized: "nearly all", bundle: .module)
        }
    }

    private static func count(_ number: Int, _ noun: String) -> String {
        let words = ["no", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        let word = words.indices.contains(number) ? words[number] : "\(number)"
        return "\(word) \(noun)\(number == 1 ? "" : "s")"
    }
}
