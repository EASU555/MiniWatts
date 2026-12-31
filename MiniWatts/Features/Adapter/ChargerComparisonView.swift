import SwiftUI

struct ChargerComparisonView: View {
    let sample: ChargerComparison
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var entry = ""

    private var meter: Double? { ChargerComparison.parse(entry, locale: locale) }
    private var stamp: String {
        sample.date.formatted(date: .numeric, time: .standard)
    }

    private func watts(_ number: Double?) -> String {
        guard let number else { return "—" }
        return number.formatted(.number.precision(.fractionLength(0...2))) + " W"
    }

    private struct Row: Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    private var readings: [Row] {
        var result = [
            Row(label: String(localized: "Input measured by phone"), value: watts(sample.input)),
            Row(label: String(localized: "Power at cell"), value: watts(sample.cell)),
            Row(label: String(localized: "USB-C input"), value: [sample.volts.map(Formatting.volts) ?? "—",
                sample.amps.map(Formatting.amps) ?? "—"].joined(separator: " · ")),
            Row(label: String(localized: "Negotiated limit"), value: watts(sample.contract?.watts)),
            Row(label: String(localized: "Reported rating"), value: watts(sample.rating))
        ]
        if let partial = sample.partial {
            result.append(Row(label: String(localized: "Partial input sensor product"), value: watts(partial)))
        }
        return result
    }

    private var report: String {
        var lines = ["MiniWatts · " + stamp]
        lines += readings.map { $0.label + "  " + $0.value }
        if let meter {
            lines.append(String(localized: "Charger display") + "  " + watts(meter))
            if let difference = sample.difference(meter: meter) {
                lines.append(String(localized: "Charger minus phone") + "  " + watts(difference))
            }
        }
        if let check = sample.check {
            lines.append(String(localized: "Comparison ended") + "  " + check.endedAt.formatted(date: .numeric, time: .standard))
            lines.append(String(localized: "Rise · duration · pack energy") + "  " + check.windowText)
            lines.append(String(localized: "Mean power · level / cell / input") + "  " + check.averageText)
            lines.append(check.summaryText)
        }
        if sample.caution { lines.append(String(localized: "High-power reading may be incomplete")) }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Sample time", value: stamp)
                    LabeledContent("Charger display") {
                        TextField("Watts", text: $entry)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.decimalPad)
                            .frame(maxWidth: 95)
                        Text(verbatim: "W").foregroundStyle(.secondary)
                    }
                    if !entry.isEmpty && meter == nil {
                        Text("Enter watts with up to two decimal places.").foregroundStyle(Color.mwLoss)
                    } else if let difference = sample.difference(meter: meter) {
                        LabeledContent("Charger minus phone", value: watts(difference))
                            .foregroundStyle(Color.mwAccent)
                    }
                } footer: {
                    Text("Enter the watts shown when you tapped Freeze. Sampling continues. The two displays may update at different times.")
                }
                Section {
                    ForEach(readings) { row in
                        LabeledContent { Text(verbatim: row.value) } label: { Text(verbatim: row.label) }
                    }
                } footer: {
                    if sample.input == nil {
                        Text("No complete input reading. A difference cannot be calculated.")
                    } else if sample.caution {
                        Text("High-power reading may be incomplete")
                    }
                }
                if let check = sample.check {
                    Section("Charging cross-check") {
                        LabeledContent("Comparison ended", value: check.endedAt.formatted(date: .numeric, time: .standard))
                        PowerCheckDetails(check: check)
                        Text(check.summaryText).font(.footnote)
                    }
                }
                ShareLink(item: report) {
                    Label("Share comparison", systemImage: "square.and.arrow.up")
                }
                .disabled(!entry.isEmpty && meter == nil)
            }
            .monospacedDigit()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Frozen sample")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
