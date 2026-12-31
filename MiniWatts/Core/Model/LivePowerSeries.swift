import Foundation

/// One point in the rolling live chart.
nonisolated struct LiveSample: Identifiable, Hashable {
    let date: Date
    let inputWatts: Double?
    let batteryWatts: Double?
    let hottestTemperature: Double?
    var id: Date { date }
}

/// The two channels share a time axis but can go missing independently.
nonisolated struct LivePowerSeries {
    struct Point: Identifiable {
        let date: Date
        let watts: Double
        let series: Int
        var id: Date { date }
    }

    static func append(_ sample: LiveSample, to samples: inout [LiveSample]) {
        guard sample.date.timeIntervalSince1970.isFinite else { return }
        if let last = samples.last {
            if sample.date == last.date {
                samples[samples.count - 1] = sample
                return
            }
            if sample.date < last.date { samples.removeAll(keepingCapacity: true) }
        }
        let cutoff = sample.date.addingTimeInterval(-180)
        var expired = max(0, samples.count - 179)
        while expired < samples.count && samples[expired].date <= cutoff { expired += 1 }
        if expired > 0 { samples.removeFirst(expired) }
        samples.append(sample)
    }

    private(set) var input: [Point] = []
    private(set) var battery: [Point] = []
    let ceiling: Double

    init(_ samples: [LiveSample]) {
        input.reserveCapacity(samples.count)
        battery.reserveCapacity(samples.count)
        // Even/odd IDs keep the two series distinct without allocating point labels.
        var inSeries = 0, cellSeries = 1
        var peak = 0.0
        var previous: Date?
        for sample in samples {
            if let previous, sample.date.timeIntervalSince(previous) > 5 {
                inSeries += 2
                cellSeries += 2
            }
            previous = sample.date
            if let value = sample.inputWatts, value.isFinite {
                peak = max(peak, value)
                input.append(Point(date: sample.date, watts: value, series: inSeries))
            } else { inSeries += 2 }
            if let value = sample.batteryWatts, value.isFinite {
                peak = max(peak, value)
                battery.append(Point(date: sample.date, watts: value, series: cellSeries))
            } else { cellSeries += 2 }
        }
        ceiling = max(peak * 1.25, 5)
    }
}
