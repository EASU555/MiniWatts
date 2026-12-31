import Foundation

/// Compare energy over matching time boundaries. The level-based figure is a
/// coarse diagnostic, never a substitute for a sensor or a correction factor.
nonisolated struct LevelRateCheck: Sendable, Equatable {
    let levelWatts: Double
    let cellWatts: Double
    let inputWatts: Double?
    let percentRise: Int
    let seconds: TimeInterval
    let packWattHours: Double
    let endedAt: Date

    var diagnosticLine: String {
        let input = inputWatts.map { String($0) } ?? "unavailable"
        return "ratio=\(ratio), levelW=\(levelWatts), cellW=\(cellWatts), inputW=\(input), "
            + "inputMayBeLow=\(inputMayBeLow), end=\(endedAt.timeIntervalSince1970), "
            + "rise=\(percentRise)%, span=\(seconds)s, pack=\(packWattHours)Wh"
    }

    var ratio: Double { levelWatts / cellWatts }
    var isLow: Bool { ratio >= 1.6 }
    var agrees: Bool { (0.7...1.3).contains(ratio) }
    /// A normal input can exceed the cell estimate because the phone also
    /// consumes power. Flag only a large discrepancy in the other direction.
    var inputMayBeLow: Bool {
        guard let inputWatts else { return false }
        return levelWatts >= 1.6 * inputWatts && levelWatts - inputWatts > 1.5
    }
}

nonisolated struct LevelRateTracker {
    private struct Source: Equatable {
        let wireless: Bool
        let profile: Int?
        let pack: Double
    }

    private struct Point {
        let date: Date
        let percent: Int
        let cellJoules: Double
        let inputJoules: Double
        let missingIntervals: Int
    }

    private var source: Source?
    private var previous: (date: Date, cell: Double, input: Double?)?
    private var points: [Point] = []
    private var cellJoules = 0.0
    private var inputJoules = 0.0
    private var missingIntervals = 0
    private(set) var result: LevelRateCheck?

    mutating func reset() {
        source = nil
        previous = nil
        points.removeAll(keepingCapacity: true)
        cellJoules = 0
        inputJoules = 0
        missingIntervals = 0
        result = nil
    }

    mutating func observe(_ sample: PowerSnapshot, pack: Double) {
        observe(date: sample.date, percent: sample.percent, watts: sample.batteryWatts,
                charging: sample.externalConnected && sample.isCharging && !sample.isChargingOnHold,
                pack: pack, inputWatts: sample.inputWatts, wireless: sample.adapterIsWireless,
                profile: sample.negotiatedProfileIndex)
    }

    mutating func observe(date: Date, percent: Int?, watts: Double?, charging: Bool, pack: Double,
                          inputWatts: Double? = nil, wireless: Bool = false, profile: Int? = nil) {
        guard charging, date.timeIntervalSince1970.isFinite,
              let percent, (0...100).contains(percent), let watts, watts.isFinite, watts >= 0,
              pack.isFinite, pack > 0 else { reset(); return }

        let current = Source(wireless: wireless, profile: profile, pack: pack)
        if let source, source != current { reset() }
        if let last = points.last {
            let step = percent - last.percent
            // A skipped or reversed percentage is not a timed 1% transition.
            if !(0...1).contains(step) || date.timeIntervalSince(last.date) > 1800 { reset() }
        }
        let input = inputWatts.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        if let old = previous {
            let dt = date.timeIntervalSince(old.date)
            if dt <= 0 || dt > 5 {
                reset()
            } else {
                cellJoules += (old.cell + watts) * 0.5 * dt
                if let a = old.input, let b = input {
                    inputJoules += (a + b) * 0.5 * dt
                } else {
                    missingIntervals += 1
                }
            }
        }
        source = current
        previous = (date, watts, input)

        // Only percentage transitions close a new window. Avoid republishing a
        // previous verdict on a plateau or after the current input goes missing.
        if let result, date.timeIntervalSince(result.endedAt) > 180
            || (result.inputWatts != nil && input == nil) { self.result = nil }
        guard points.last?.percent != percent else { return }
        result = nil
        points.append(Point(date: date, percent: percent, cellJoules: cellJoules,
                            inputJoules: inputJoules, missingIntervals: missingIntervals))
        if points.count > 10 { points.removeFirst() }

        // The initial sample may have arrived halfway through a percentage.
        guard points.count >= 5, let first = points.dropFirst().first, let last = points.last else { return }
        let span = last.date.timeIntervalSince(first.date)
        let rise = last.percent - first.percent
        guard rise >= 3, span >= 90 else { return }
        let cell = (last.cellJoules - first.cellJoules) / span
        let estimate = Double(rise) / 100 * pack * 3600 / span
        guard cell.isFinite, cell >= 1, estimate.isFinite else { return }
        let measured = (last.inputJoules - first.inputJoules) / span
        let complete = last.missingIntervals == first.missingIntervals && measured.isFinite
        result = LevelRateCheck(levelWatts: estimate, cellWatts: cell,
                                inputWatts: complete ? measured : nil, percentRise: rise,
                                seconds: span, packWattHours: pack, endedAt: last.date)
    }
}
