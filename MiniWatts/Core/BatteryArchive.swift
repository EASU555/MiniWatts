import Foundation
import Observation

/// Shared with the app's Shortcuts action, including a background launch.
@MainActor @Observable
final class BatteryArchive {
    private let store: BatteryArchiveStore

    init(model: String) {
        store = BatteryArchiveStore(model: model)
    }

    /// At the nominal cell voltage, the newest available full charge capacity
    /// gives an optional fallback for a single-cell phone, never an iPad pack.
    func energyEstimate(for model: String) -> (day: String, wattHours: Double)? {
        guard model.hasPrefix("iPhone"), model != "iPhone19,4" else { return nil }
        for day in days {
            guard let capacity = day.capacity else { continue }
            let wh = (capacity * 3.87 / 10).rounded() / 100
            if BatteryEnergyInput.range.contains(wh) { return (day.id, wh) }
        }
        return nil
    }
    private var revision = -1
    private var operations = 0
    private(set) var days: [BatteryDay] = []
    private(set) var summary: ImportSummary?
    /// The last import came from the share sheet, which opens one file however many
    /// were selected. The page says so, or the others would go missing unexplained.
    private(set) var lastImportWasShared = false
    var errorMessage: String?
    var selectedID: String? {
        didSet { if selectedID != oldValue { summary = nil } }
    }

    var isBusy: Bool { operations > 0 }
    var selected: BatteryDay? { days.first { $0.id == selectedID } ?? days.first }
    var chosenID: String {
        get { selected?.id ?? "" }
        set { selectedID = newValue }
    }

    func load() async {
        guard revision < 0 else { return }
        do {
            apply(try await store.load())
        } catch {
            errorMessage = String(localized: "The battery archive could not be read. The original file was left untouched.")
        }
    }

    @discardableResult
    func ingest(_ inputs: [BatteryLogInput], shared: Bool = false) async -> ImportSummary? {
        operations += 1
        defer { operations -= 1 }
        do {
            let (result, report) = try await store.ingest(inputs)
            if result.revision >= revision {
                apply(result)
                if let day = report.importedDay { selectedID = day }
                summary = report
                lastImportWasShared = shared
            }
            return report
        } catch {
            if !(error is CancellationError) {
                errorMessage = String(localized: "Could not update the battery archive. No changes were saved.")
            }
            return nil
        }
    }

    func remove(day: String?) async {
        operations += 1
        defer { operations -= 1 }
        do {
            let result = try await store.remove(day)
            guard result.revision >= revision else { return }
            apply(result)
            selectedID = nil
            summary = nil
        } catch {
            errorMessage = String(localized: "Could not update the battery archive. No changes were saved.")
        }
    }

    private func apply(_ result: BatteryArchiveStore.Snapshot) {
        guard result.revision >= revision else { return }
        days = result.days
        revision = result.revision
        errorMessage = result.replacedUnreadable
            ? String(localized: "Some battery records could not be read. All readable dates were kept and the original archive was backed up.")
            : nil
    }
}
