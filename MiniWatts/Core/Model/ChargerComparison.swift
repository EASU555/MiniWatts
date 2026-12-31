import Foundation

/// A frozen, shareable subset. Never retain the adapter dictionary, serial or raw log.
nonisolated struct ChargerComparison: Identifiable {
    let id = UUID()
    let date: Date
    let input: Double?
    let partial: Double?
    let cell: Double?
    let volts: Double?
    let amps: Double?
    let contract: PDContract?
    let rating: Double?
    let caution: Bool
    let check: LevelRateCheck?

    init(_ sample: PowerSnapshot, model: String, check: LevelRateCheck? = nil) {
        self.check = check
        date = sample.date
        input = sample.inputWatts
        partial = sample.partialInputWatts
        cell = sample.batteryWatts
        volts = sample.usbInputVoltage
        amps = sample.usbInputCurrent
        contract = sample.negotiatedContract
        rating = sample.reportedAdapterWatts
        caution = sample.mayReadHalfInput(model: model)
    }

    static func parse(_ text: String, locale: Locale) -> Double? {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
            .replacingOccurrences(of: "。", with: ".")
        guard normalized.wholeMatch(of: /[0-9]{1,4}(?:\.[0-9]{1,2})?/) != nil else { return nil }
        return Double(normalized)
    }

    /// The external display and the phone can have different sampling windows.
    /// Never substitute a limit, cell power or a partial measurement for input.
    func difference(meter: Double?) -> Double? {
        guard let meter, meter.isFinite, meter >= 0, let input, input.isFinite else { return nil }
        return meter - input
    }
}
