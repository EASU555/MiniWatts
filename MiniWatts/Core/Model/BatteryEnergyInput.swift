import Foundation

nonisolated enum BatteryEnergyInput {
    static let range: ClosedRange<Double> = 1...100

    static func normalized(_ value: Double) -> Double {
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        return (clamped * 100).rounded() / 100
    }

    /// Accept the keyboard's decimal separator and a period from pasted specs.
    /// Reject grouping separators, so "36.59" cannot be read as 3659.
    static func parse(_ text: String, locale: Locale) -> Double? {
        let separator = locale.decimalSeparator ?? "."
        var decimal = ""
        var sawSeparator = false
        for character in text.trimmingCharacters(in: .whitespacesAndNewlines) {
            if character == "." || String(character) == separator {
                guard !sawSeparator else { return nil }
                decimal.append(".")
                sawSeparator = true
            } else if let digit = character.wholeNumberValue, (0...9).contains(digit) {
                decimal.append(String(digit))
            } else {
                return nil
            }
        }
        guard let value = Double(decimal), value.isFinite, value > 0 else { return nil }
        return normalized(value)
    }
}
