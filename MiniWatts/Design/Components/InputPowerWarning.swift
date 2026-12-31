import SwiftUI

/// Shared wording for a partial sensor path, never a calibrated charger reading.
struct InputPowerWarning: View {
    let snapshot: PowerSnapshot

    var body: some View {
        if let partial = snapshot.partialInputWatts, snapshot.externalConnected {
            VStack(alignment: .leading, spacing: 8) {
                Label("Incomplete input reading", systemImage: "exclamationmark.triangle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.mwLoss)
                Text("The input sensors account for less power than reaches the cell. The main reading uses battery-side power; complete input power is unavailable, not estimated or doubled.")
                    .font(.caption)
                    .foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text("Partial input sensor product")
                    Spacer(minLength: 8)
                    Text(verbatim: String(format: "%.1f W", partial))
                        .monospacedDigit()
                }
                .font(.caption2)
                .foregroundStyle(Color.mwMuted)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

struct HighPowerCaution: View {
    var showsDetails = false
    @Environment(PowerMonitor.self) private var monitor

    var body: some View {
        if monitor.mayReadHalfInput || monitor.levelRateCheck != nil {
            VStack(alignment: .leading, spacing: 8) {
                if monitor.mayReadHalfInput {
                    Label("High-power reading may be incomplete", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Color.mwLoss)
                    Text("On iPhone 18 Pro, both input and battery sensors can read low during high-power wired charging. The complete power is unknown and is not automatically doubled.")
                }
                if let check = monitor.levelRateCheck {
                    HStack {
                        Text("Comparison ended")
                        Spacer()
                        Text(check.endedAt, format: .dateTime.hour().minute().second())
                    }.font(.caption2)
                    Text(check.summaryText)
                        .foregroundStyle(check.inputMayBeLow ? Color.mwLoss : Color.mwMuted)
                    if showsDetails { PowerCheckDetails(check: check) }
                    Text("This comparison is experimental, takes several minutes and depends on the configured battery energy. It is not a real-time power measurement.")
                }
            }
            .font(.caption).foregroundStyle(Color.mwMuted)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        }
    }
}

extension LevelRateCheck {
    var summaryText: String {
        if inputMayBeLow {
            return String(localized: "The level estimate exceeds the measured input. Check the charger display and battery energy setting.")
        }
        if isLow { return String(localized: "Level comparison suggests the cell reading may be low.") }
        if agrees { return String(localized: "Level comparison is consistent with the cell reading.") }
        return String(localized: "Level comparison is inconclusive.")
    }

    var windowText: String {
        String(format: "+%d%% · %.0f s · %.2f Wh", percentRise, seconds, packWattHours)
    }

    var averageText: String {
        let input = inputWatts.map(Formatting.watts) ?? "—"
        return [Formatting.watts(levelWatts), Formatting.watts(cellWatts), input].joined(separator: " / ") + " W"
    }
}

struct PowerCheckDetails: View {
    let check: LevelRateCheck

    var body: some View {
        LabeledContent("Rise · duration · pack energy", value: check.windowText)
            .monospacedDigit()
        LabeledContent("Mean power · level / cell / input", value: check.averageText)
            .monospacedDigit()
        if check.inputWatts == nil {
            Text("Input samples are incomplete. Only the cell average is compared with the level estimate.")
                .font(.caption).foregroundStyle(Color.mwMuted)
        }
    }
}
