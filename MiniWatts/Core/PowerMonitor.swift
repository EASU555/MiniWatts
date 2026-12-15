import Foundation
import Observation
import UIKit

/// One point in the rolling live chart.
nonisolated struct LiveSample: Identifiable, Hashable {
    let date: Date
    let inputWatts: Double?
    let batteryWatts: Double?
    let hottestTemperature: Double?
    var id: Date { date }
}

enum HistoryStorageState: Equatable {
    case loading
    case ready
    case recoveredFromBackup
    case loadFailed
    case saveFailed
    case backupFailed
}

/// Drives every probe on a one-second tick and merges the results into one
/// observable object the whole UI reads from.
@Observable
final class PowerMonitor {
    // MARK: Published state

    private(set) var snapshot = PowerSnapshot()
    private(set) var live: [LiveSample] = []
    private(set) var devices: [ExternalBatteryDevice] = []
    private(set) var sessions: [ChargeSession] = []
    private(set) var currentSession: ChargeSession?
    private(set) var sessionTotals = EnergyTotals()
    /// Watts estimated from how fast the percentage moves. The only way to see
    /// discharge power: no discharge-current sensor is exposed to a sandboxed app.
    private(set) var rateEstimateWatts: Double?
    private(set) var chargeForecast: ChargeForecast?
    @ObservationIgnored private var chargeForecastTracker = ChargeForecastTracker()
    private(set) var levelRateCheck: LevelRateCheck?
    @ObservationIgnored private var levelRateTracker = LevelRateTracker()
    private(set) var cpuSampledAt: Date?
    private(set) var cpuIntervalSeconds: TimeInterval?
    private var latestNetworkInterfaceNames: [String] = []
    private var latestNetworkInterval: TimeInterval?
    private(set) var diagnostics: [String] = []
    private(set) var batteryLevelSource = "unavailable"
    private(set) var batteryLevelSampledAt: Date?
    private(set) var batteryLevelChangedAt: Date?
    private(set) var batteryLevelCandidates = "—"
    private(set) var sensorsAvailable = false
    /// The primary private-sensor read has stalled. The independent fallback
    /// never creates a second HID client and may have fewer measurements.
    private(set) var isUsingFallbackSampling = false
    private(set) var liveActivityRecoveryStatus = LiveActivityRecoveryStatus.idle
    private(set) var liveActivityRecoveryDetail = ""
    /// Every power source powerd reports, not just the internal battery.
    ///
    /// BatteryCenter is built on this same list — it has a `_BCPowerSourceController`
    /// and registers for power-source change notifications — so if accessories are
    /// reachable at all from a sandboxed app, they show up here.
    private(set) var powerSources: [[String: Any]] = []
    /// False until the session file has been read. Nothing is written before then:
    /// the load is asynchronous now, and a save that landed first would overwrite
    /// the whole history with an empty array.
    private(set) var isLoaded = false
    private(set) var historyStorageState: HistoryStorageState = .loading
    private(set) var historyStorageDetail = ""

    /// Whether to hold the screen awake while the phone is plugged in.
    ///
    /// The screen locking is what used to end a charge session two minutes in — the
    /// tick stops with the app, and a full charge could never be recorded. Applied
    /// by `RootView`, which is where UIKit belongs; `Core` stays UI-free.
    var keepScreenAwakeWhileCharging: Bool {
        didSet { UserDefaults.standard.set(keepScreenAwakeWhileCharging, forKey: Self.keepAwakeKey) }
    }

    /// Manually controls the persistent Live Activity. It stays up across charger
    /// changes until the user turns it off; ActivityKit owns the surface while the
    /// sensor tick remains the single source of truth for its content.
    var liveActivityEnabled: Bool {
        didSet {
            appendDiagnosticEvent("action: Live Activity enabled=\(liveActivityEnabled)")
            UserDefaults.standard.set(liveActivityEnabled, forKey: Self.liveActivityEnabledKey)
            if liveActivityEnabled {
                liveActivityController.restart(snapshot: snapshot,
                                               leadingItem: liveActivityLeadingItem,
                                               selectedMetric: liveActivityMetric,
                                               minimalMetric: liveActivityMinimalSelection.resolvedMetric(primary: liveActivityMetric))
            } else {
                liveActivityController.endIfNeeded()
            }
        }
    }

    var liveActivityLeadingItem: LiveActivityLeadingItem {
        didSet {
            guard liveActivityLeadingItem != oldValue else { return }
            appendDiagnosticEvent("action: left metric=\(liveActivityLeadingItem.rawValue)")
            UserDefaults.standard.set(liveActivityLeadingItem.rawValue,
                                      forKey: Self.liveActivityLeadingItemKey)
            liveActivityController.reconcile(snapshot: snapshot,
                                             leadingItem: liveActivityLeadingItem,
                                             selectedMetric: liveActivityMetric,
                                             minimalMetric: liveActivityMinimalSelection.resolvedMetric(primary: liveActivityMetric),
                                             enabled: liveActivityEnabled,
                                             forceUpdate: true)
            liveActivityController.restartAfterDisplayPreferenceChange()
        }
    }

    var liveActivityMetric: LiveActivityMetric {
        didSet {
            guard liveActivityMetric != oldValue else { return }
            appendDiagnosticEvent("action: right metric=\(liveActivityMetric.rawValue)")
            UserDefaults.standard.set(liveActivityMetric.rawValue, forKey: Self.liveActivityMetricKey)
            liveActivityController.reconcile(snapshot: snapshot,
                                             leadingItem: liveActivityLeadingItem,
                                             selectedMetric: liveActivityMetric,
                                             minimalMetric: liveActivityMinimalSelection.resolvedMetric(primary: liveActivityMetric),
                                             enabled: liveActivityEnabled,
                                             forceUpdate: true)
            liveActivityController.restartAfterDisplayPreferenceChange()
        }
    }

    var liveActivityMinimalSelection: LiveActivityMinimalSelection {
        didSet {
            guard liveActivityMinimalSelection != oldValue else { return }
            appendDiagnosticEvent("action: minimal metric=\(liveActivityMinimalSelection.rawValue)")
            UserDefaults.standard.set(liveActivityMinimalSelection.rawValue,
                                      forKey: Self.liveActivityMinimalSelectionKey)
            liveActivityController.reconcile(snapshot: snapshot,
                                             leadingItem: liveActivityLeadingItem,
                                             selectedMetric: liveActivityMetric,
                                             minimalMetric: liveActivityMinimalSelection.resolvedMetric(primary: liveActivityMetric),
                                             enabled: liveActivityEnabled,
                                             forceUpdate: true)
            liveActivityController.restartAfterDisplayPreferenceChange()
        }
    }

    /// ActivityKit's relevance hint is a preference, not a placement command.
    /// Keep the previous value (1) for existing installations until changed.
    var liveActivityRelevanceScore: Int {
        didSet {
            guard liveActivityRelevanceScore != oldValue else { return }
            appendDiagnosticEvent("action: Live Activity relevance=\(liveActivityRelevanceScore)")
            UserDefaults.standard.set(liveActivityRelevanceScore,
                                      forKey: Self.liveActivityRelevanceScoreKey)
            liveActivityController.setRelevanceScore(liveActivityRelevanceScore)
            liveActivityController.reconcile(snapshot: snapshot,
                                             leadingItem: liveActivityLeadingItem,
                                             selectedMetric: liveActivityMetric,
                                             minimalMetric: liveActivityMinimalSelection.resolvedMetric(primary: liveActivityMetric),
                                             enabled: liveActivityEnabled,
                                             forceUpdate: true)
            liveActivityController.restartAfterDisplayPreferenceChange()
        }
    }

    var liveActivitiesAvailable: Bool {
        ChargingLiveActivityController.areActivitiesEnabled
    }

    var liveActivityShowsTemperatureTrend: Bool {
        didSet {
            guard liveActivityShowsTemperatureTrend != oldValue else { return }
            UserDefaults.standard.set(liveActivityShowsTemperatureTrend, forKey: Self.liveActivityTrendKey)
            liveActivityController.showsTemperatureTrend = liveActivityShowsTemperatureTrend
            liveActivityController.reconcile(snapshot: snapshot,
                                             leadingItem: liveActivityLeadingItem,
                                             selectedMetric: liveActivityMetric,
                                             minimalMetric: liveActivityMinimalSelection.resolvedMetric(primary: liveActivityMetric),
                                             enabled: liveActivityEnabled, forceUpdate: true)
            liveActivityController.restartAfterDisplayPreferenceChange()
        }
    }

    func setPiPPriority(_ active: Bool) {
        liveActivityController.setPiPPriority(active)
    }

    func refreshLiveActivityAfterPiPStart() {
        guard liveActivityEnabled else { return }
        liveActivityController.refreshAfterPiPStart()
    }

    /// Explicit recovery path for an ActivityKit presentation that disappeared
    /// while its retained Activity object still claims to be active.
    func restoreDynamicIsland() {
        guard liveActivityEnabled else { return }
        if let context = samplingGapContext?() {
            ProblemReportRecorder.shared.record("coexistence", "user reported missing Dynamic Island; \(context)")
        }
        liveActivityController.restoreDynamicIsland(
            snapshot: snapshot, leadingItem: liveActivityLeadingItem,
            selectedMetric: liveActivityMetric,
            minimalMetric: liveActivityMinimalSelection.resolvedMetric(primary: liveActivityMetric)
        )
    }

    func restartLiveActivityWithPictureInPicture() {
        guard liveActivityEnabled else { return }
        appendDiagnosticEvent("action: coordinated Live Activity and PiP restart tapped")
        liveActivityController.restart(snapshot: snapshot,
                                       leadingItem: liveActivityLeadingItem,
                                       selectedMetric: liveActivityMetric,
                                       minimalMetric: liveActivityMinimalSelection.resolvedMetric(primary: liveActivityMetric))
    }

    func recoverLiveActivityAfterEnteringForeground() {
        guard liveActivityEnabled else { return }
        liveActivityController.recoverAfterEnteringForeground(
            snapshot: snapshot,
            leadingItem: liveActivityLeadingItem,
            selectedMetric: liveActivityMetric,
            minimalMetric: liveActivityMinimalSelection.resolvedMetric(primary: liveActivityMetric)
        )
    }

    let thermal = ThermalMonitor()
    let temperatureHistory = TemperatureHistoryController()

    /// Direct fan-out from the sensor tick. Unlike a SwiftUI `onChange`, this
    /// continues while Picture in Picture keeps the process running off screen.
    @ObservationIgnored var onTick: ((PowerSnapshot) -> Void)?
    @ObservationIgnored var samplingGapContext: (() -> String)?
    @ObservationIgnored var prepareLiveActivityPresentationForRestart: (@MainActor () async -> Bool)? {
        didSet { liveActivityController.preparePresentationForRestart = prepareLiveActivityPresentationForRestart }
    }
    @ObservationIgnored var finishLiveActivityPresentationRestart: (@MainActor () -> Void)? {
        didSet { liveActivityController.finishPresentationRestart = finishLiveActivityPresentationRestart }
    }

    /// Usable pack energy, used to turn %/h into watts. Read from IOKit where the
    /// sandbox allows it, otherwise from the value the user sets in Settings.
    var batteryWattHours: Double {
        get {
            if let capacity = snapshot.designCapacity, capacity > 0 {
                return Double(capacity) * Self.nominalCellVoltage / 1000
            }
            return configuredBatteryWattHours
        }
    }

    var configuredBatteryWattHours: Double {
        didSet {
            UserDefaults.standard.set(configuredBatteryWattHours, forKey: Self.wattHoursKey)
            if configuredBatteryWattHours != oldValue { levelRateTracker.reset(); levelRateCheck = nil }
        }
    }

    var deviceModelIdentifier: String { Self.machineIdentifier }
    var mayReadHalfInput: Bool { snapshot.mayReadHalfInput(model: Self.machineIdentifier) }
    var modelBatteryRating: Double? {
        switch Self.machineIdentifier {
        case "iPhone19,3", "iPhone19,7": 21.75
        case "iPhone18,2": 19.7
        default: nil
        }
    }

    /// For screen/lifecycle policy only: a failed source read must not release
    /// the screen while the last confirmed observation still had a charger.
    /// This retained state is not a current measurement.
    var externalPowerConnectedForLifecycle: Bool {
        snapshot.externalConnectionObservation ?? lastExternalConnected ?? false
    }

    // MARK: Private

    private static let nominalCellVoltage = 3.87
    private static let wattHoursKey = "batteryWattHours"
    private static let keepAwakeKey = "keepScreenAwakeWhileCharging"
    // A new key deliberately does not inherit the old "automatic while charging"
    // preference. Build 12 changes this to an explicit persistent user action.
    private static let liveActivityEnabledKey = "liveActivityManualEnabled"
    private static let liveActivityLeadingItemKey = "liveActivityLeadingItem"
    private static let liveActivityMetricKey = "liveActivityMetric"
    private static let liveActivityMinimalSelectionKey = "liveActivityMinimalSelection"
    private static let liveActivityRelevanceScoreKey = "liveActivityRelevanceScore"
    private static let liveWindow = 180
    private static let maximumContinuousSampleInterval: TimeInterval = 10
    private static let rateEstimateMaximumAge: TimeInterval = 30 * 60

    private let probe = SensorProbe()
    private let fallbackProbe = SensorProbe(readsHID: false)
    private let systemBatteryLevel = SystemBatteryLevelReader()
    private let batteryCenter = BatteryCenterBridge()
    private let energy = EnergyAccumulator()
    private let store = SessionStore()
    private let liveActivityController = ChargingLiveActivityController()
    @ObservationIgnored private var islandTelemetryTracker = IslandTelemetryTracker()
    private static let liveActivityTrendKey = "liveActivityShowsTemperatureTrend"

    private var task: Task<Void, Never>?
    private var samplingCoordinator = SensorSamplingCoordinator()
    private var ioKitAvailable = false
    private var hidServiceCount: Int?
    private var tick = 0
    private var rescanWhenPrimaryReturns = false
    private var lastSampleWrite: Date = .distantPast
    private var lastPersist: Date = .distantPast
    private var lastExternalConnected: Bool?
    /// The last moment the phone was actually observed plugged in. A session is
    /// closed at this point rather than at `.now`, so a charge that ended while the
    /// app was suspended is not recorded as having run until the app came back.
    private var lastConnectedObservation: Date?
    /// An explicit delete invalidates an asynchronous load already in flight.
    private var sessionLoadGeneration = 0
    private var sessionLoadInFlight = false
    /// Late write callbacks must not overwrite the status of a newer save/delete.
    private var storeOperationGeneration = 0
    private var percentLog: [(date: Date, percent: Int)] = []
    private var lastChargingFlag: Bool?
    private var lastThermalObservation: (date: Date, wasThrottling: Bool)?
    private var sessionNeedsNewSegment = false
    private var diagnosticEvents: [String] = []
    private var lastReportCheckpoint = Date.distantPast
    private var lastElectricalEvidenceWrite = Date.distantPast
    @ObservationIgnored private var lastPublishedSampleAt: Date?
    @ObservationIgnored private var recentSampleTimings: [SampleTimingTrace] = []
    @ObservationIgnored private var recentActivityUpdates: [ActivityTimingTrace] = []
    @ObservationIgnored private var recentElectricalEvidence: [ElectricalEvidenceTrace] = []
    @ObservationIgnored private var latestBatteryLevelCandidates: BatteryLevelCandidates?
    private static let timingTraceLimit = 60

    init() {
        let defaults = UserDefaults.standard
        let stored = defaults.double(forKey: Self.wattHoursKey)
        configuredBatteryWattHours = stored > 0 ? stored : 15.0
        // Defaults to on: recording a whole charge is the point of the History tab,
        // and it cannot happen if the screen locks after thirty seconds.
        keepScreenAwakeWhileCharging = defaults.object(forKey: Self.keepAwakeKey) as? Bool ?? true
        liveActivityEnabled = defaults.object(forKey: Self.liveActivityEnabledKey) as? Bool ?? false
        liveActivityLeadingItem = defaults.string(forKey: Self.liveActivityLeadingItemKey)
            .flatMap(LiveActivityLeadingItem.init(rawValue:)) ?? .statusIcon
        liveActivityMetric = defaults.string(forKey: Self.liveActivityMetricKey)
            .flatMap(LiveActivityMetric.init(rawValue:)) ?? .chargingPower
        liveActivityMinimalSelection = LiveActivityMinimalSelection.loadWithTemperaturePriority(
            from: defaults, selectionKey: Self.liveActivityMinimalSelectionKey)
        let savedRelevanceScore = defaults.object(forKey: Self.liveActivityRelevanceScoreKey) as? Int
        liveActivityRelevanceScore = savedRelevanceScore == 0 ? 0 : 1
        liveActivityShowsTemperatureTrend = defaults.object(forKey: Self.liveActivityTrendKey) as? Bool ?? true
        liveActivityController.setRelevanceScore(liveActivityRelevanceScore)
        liveActivityController.showsTemperatureTrend = liveActivityShowsTemperatureTrend
        systemBatteryLevel.onSystemChange = { [weak self] in
            self?.refreshIfDue(minimumInterval: 0)
        }
        liveActivityController.onRecoveryStatusChange = { [weak self] status in
            self?.liveActivityRecoveryStatus = status
            if case let .failed(details) = status {
                self?.appendDiagnosticEvent("Live Activity restart failed: \(details)")
            }
        }
        liveActivityController.onDetailChange = { [weak self] detail in
            self?.liveActivityRecoveryDetail = detail
        }
        liveActivityController.onDiagnostic = { [weak self] message in
            self?.appendDiagnosticEvent("Live Activity: \(message)")
        }
        liveActivityController.onUpdateTrace = { [weak self] trace in
            self?.recordActivityUpdate(trace)
        }
        collectDiagnostics()
        appendDiagnosticEvent("monitor initialized model=\(Self.machineIdentifier) iOS=\(UIDevice.current.systemVersion)")
        Task { await loadStoredSessions() }
        Task { await temperatureHistory.load() }
    }

    /// Reads the session file off the main thread and merges it in.
    private func loadStoredSessions() async {
        guard !sessionLoadInFlight else { return }
        sessionLoadInFlight = true
        let generation = sessionLoadGeneration
        let result = await store.loaded()
        sessionLoadInFlight = false
        guard generation == sessionLoadGeneration else { return }

        let stored: [ChargeSession]
        switch result {
        case .loaded(let sessions):
            stored = sessions
            historyStorageState = .ready
            historyStorageDetail = ""
        case .recovered(let sessions, let reason):
            stored = sessions
            historyStorageState = .recoveredFromBackup
            historyStorageDetail = reason
            appendDiagnosticEvent("history restored from backup: \(reason)")
        case .failed(let reason):
            // Do not turn an unreadable file into an empty history. In particular,
            // keep `isLoaded` false so a subsequent periodic save cannot erase it.
            isLoaded = false
            historyStorageState = .loadFailed
            historyStorageDetail = reason
            appendDiagnosticEvent("history load failed; writes held: \(reason)")
            return
        }
        let restored = stored.map { session in
            // A session left open by a crash or a force quit is closed at its
            // last recorded point rather than being resumed.
            guard session.end == nil else { return session }
            var closed = session
            closed.end = session.start.addingTimeInterval(session.samples.last?.offset ?? 0)
            return closed
        }
        .filter(Self.isWorthKeeping)
        // A charge may have started and finished while the file was being read, so
        // merge rather than assign, keeping whatever this run has already recorded.
        let known = Set(sessions.map(\.id))
        sessions = (sessions + restored.filter { !known.contains($0.id) })
            .sorted { $0.start > $1.start }
        isLoaded = true
    }

    func retryLoadingHistory() {
        guard historyStorageState == .loadFailed, !sessionLoadInFlight else { return }
        historyStorageState = .loading
        Task { await loadStoredSessions() }
    }

    // MARK: Lifecycle

    func start() {
        systemBatteryLevel.prepareForForeground()
        guard task == nil else { return }
        samplingCoordinator.start(at: ProcessInfo.processInfo.systemUptime)
        appendDiagnosticEvent("sampling started")
        refreshIfDue()
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.refreshIfDue()
            }
        }
    }

    /// Stops the tick but leaves any open session open.
    ///
    /// This is what ordinary backgrounding does now; an active floating PiP keeps the
    /// tick running. Backgrounding used to close the session, which made
    /// the History tab close to useless: `scenePhase` leaves `.active` for a pulled-down
    /// Control Center, an incoming call, the app switcher and the screen locking, so an
    /// overnight charge was recorded as a scatter of two-minute fragments instead of one
    /// session. The integrator already discards gaps longer than ten seconds, so a
    /// resumed session reports honest totals and `integratedSeconds` records how much of
    /// the wall clock was actually watched.
    func pause() {
        temperatureHistory.pause()
        task?.cancel()
        task = nil
        // A blocking probe cannot be cancelled midway. Discard its result if it
        // arrives after sampling was stopped, without ever blocking the UI actor.
        samplingCoordinator.pause()
        isUsingFallbackSampling = false
        breakSampleContinuity()
        appendDiagnosticEvent("sampling paused")
        persist()
    }

    /// A hidden video-call PiP can keep a compositor callback alive more reliably
    /// than a sleeping task in the background. Coalesce both drivers here so they
    /// never perform the relatively expensive IOKit/HID read twice in one second.
    func refreshIfDue(minimumInterval: TimeInterval = 0.8) {
        // The normal HID client is never duplicated or called concurrently. If
        // its actor stalls, a separate HID-free probe can keep available system
        // information moving without presenting old temperatures as current.
        let previousMode = samplingCoordinator.isDegraded
        let requests = samplingCoordinator.poll(at: ProcessInfo.processInfo.systemUptime,
                                                minimumInterval: minimumInterval)
        updateSamplingMode(previouslyDegraded: previousMode)
        guard !requests.isEmpty else { return }
        for ticket in requests {
            tick += 1
            let primary = ticket.source == .primary
            let selectedProbe = primary ? probe : fallbackProbe
            let rescanAfterward = primary && (tick % 15 == 0 || rescanWhenPrimaryReturns)
            if primary { rescanWhenPrimaryReturns = false }
            Task { [weak self, selectedProbe] in
                let raw = await selectedProbe.read(rescanAfterward: rescanAfterward)
                guard let self else { return }
                let previousMode = self.samplingCoordinator.isDegraded
                let completion = self.samplingCoordinator.finish(
                    ticket, at: ProcessInfo.processInfo.systemUptime)
                self.updateSamplingMode(previouslyDegraded: previousMode)
                guard completion != .discard else { return }
                self.apply(raw)
            }
        }
    }

    private func updateSamplingMode(previouslyDegraded: Bool) {
        let degraded = samplingCoordinator.isDegraded
        guard degraded != previouslyDegraded else { return }
        isUsingFallbackSampling = degraded
        breakSampleContinuity()
        if degraded {
            appendDiagnosticEvent("primary sensor read timed out; HID-free fallback active; \(probe.progress.diagnostic)")
        } else {
            appendDiagnosticEvent("primary sensor reads recovered; fallback stopped")
        }
    }

    private func apply(_ raw: SensorProbe.Sample) {
        thermal.update()
        ioKitAvailable = raw.ioKitAvailable
        hidServiceCount = raw.hidServiceCount
        sensorsAvailable = (raw.hidServiceCount ?? 0) > 0
        let sources = raw.sources
        #if DEBUG
        // Only the Raw data screen reads this, and that screen is Debug-only, so a
        // Release build was republishing the whole array once a second for nobody.
        powerSources = sources
        #endif
        let internalBattery = sources.first { ($0["Type"] as? String) == "InternalBattery" } ?? sources.first
        let previousBatteryLevelSource = batteryLevelSource
        let levelReading = systemBatteryLevel.read(powerSource: internalBattery)
        updateBatteryLevelDiagnostics(levelReading)
        if previousBatteryLevelSource != batteryLevelSource {
            chargeForecastTracker.reset()
            if chargeForecast != nil { chargeForecast = nil }
        }

        let publishedAt = Date.now
        cpuSampledAt = raw.cpuSampledAt
        cpuIntervalSeconds = raw.cpuIntervalSeconds
        latestNetworkInterfaceNames = raw.network.interfaceNames
        latestNetworkInterval = raw.network.intervalSeconds
        recordSampleTiming(raw, publishedAt: publishedAt)
        let current = PowerSnapshot(date: publishedAt,
                                    systemBatteryPercent: levelReading?.percent,
                                    cpuUsagePercent: raw.cpuUsagePercent,
                                    downloadBytesPerSecond: raw.network.downloadBytesPerSecond,
                                    uploadBytesPerSecond: raw.network.uploadBytesPerSecond,
                                    registry: raw.registry,
                                    powerSource: internalBattery,
                                    adapterDetails: raw.adapterDetails,
                                    sensors: raw.sensors,
                                    chargeStatus: raw.chargeStatus)
        snapshot = current
        if tick == 1 { collectDiagnostics() }
        recordElectricalEvidence(current)
        if Date.now.timeIntervalSince(lastReportCheckpoint) >= 30 {
            lastReportCheckpoint = .now
            appendDiagnosticEvent("checkpoint: percent=\(current.percent.map(String.init) ?? "nil") "
                + "source=\(batteryLevelSource) sample=\(current.date.timeIntervalSince1970) "
                + "inputW=\(current.inputWatts.map { String(format: "%.2f", $0) } ?? "nil") "
                + "batteryC=\(current.batteryTemperature.map { String(format: "%.1f", $0) } ?? "nil") "
                + "cpu=\(current.cpuUsagePercent.map { String(format: "%.1f", $0) } ?? "nil") "
                + "thermal=\(thermal.state.rawValue) activity=\(liveActivityRecoveryStatus) "
                + "probeMs=\(String(format: "%.1f", raw.elapsedMilliseconds))")
        }
        if let connected = current.externalConnectionObservation,
           lastExternalConnected != connected {
            appendDiagnosticEvent("power: externalConnected=\(connected)")
        }

        // Charger-side sensors only exist while something is plugged in, so the
        // service list is re-enumerated on every plug event and occasionally after.
        if let connected = current.externalConnectionObservation,
           lastExternalConnected != connected {
            // The next sample sees newly enumerated charger sensors. The scan
            // itself stays on the probe actor instead of stalling scrolling.
            if samplingCoordinator.isDegraded {
                rescanWhenPrimaryReturns = true
            } else {
                Task { [probe] in await probe.rescan() }
            }
        }
        if tick % 5 == 1 {
            devices = batteryCenter.read()
        }

        appendLive(current)
        updateRateEstimate(current)
        updateChargeForecast(current)
        updateSession(current)
        liveActivityController.telemetry = islandTelemetryTracker.update(
            snapshot: current, session: currentSession, thermalState: thermal.state.rawValue)
        temperatureHistory.record(current, rates: liveActivityController.telemetry?.temperatureRates ?? [:])
        liveActivityController.reconcile(snapshot: current,
                                         leadingItem: liveActivityLeadingItem,
                                         selectedMetric: liveActivityMetric,
                                         minimalMetric: liveActivityMinimalSelection.resolvedMetric(primary: liveActivityMetric),
                                         enabled: liveActivityEnabled)
        if let connected = current.externalConnectionObservation {
            lastExternalConnected = connected
        }
        onTick?(current)
    }

    private func appendLive(_ snapshot: PowerSnapshot) {
        let sample = LiveSample(date: snapshot.date,
                                inputWatts: snapshot.inputWatts,
                                batteryWatts: snapshot.batteryWatts,
                                hottestTemperature: snapshot.hottestSensor?.value)
        live.append(sample)
        if live.count > Self.liveWindow {
            live.removeFirst(live.count - Self.liveWindow)
        }
    }

    // MARK: Sessions

    private func updateSession(_ snapshot: PowerSnapshot) {
        switch SamplingSessionAction.decide(externalConnection: snapshot.externalConnectionObservation) {
        case .record:
            lastConnectedObservation = snapshot.date
            if currentSession == nil {
                openSession(snapshot)
            }
            energy.add(snapshot)
            sessionTotals = energy.totals
            recordSample(snapshot)
        case .close:
            closeSessionIfNeeded()
        case .hold:
            breakSampleContinuity()
            // Preserve the last confirmed charger observation and the open
            // session. A missing reading cannot identify its end.
            return
        }

        if currentSession != nil, snapshot.date.timeIntervalSince(lastPersist) >= 30 {
            persist()
        }
    }

    private func openSession(_ snapshot: PowerSnapshot) {
        energy.reset()
        sessionTotals = energy.totals
        currentSession = ChargeSession(start: snapshot.date,
                                       startPercent: snapshot.percent,
                                       adapterName: snapshot.adapterName,
                                       adapterRatedWatts: snapshot.adapterRatedWatts,
                                       isWireless: snapshot.isWirelessInput)
        lastSampleWrite = .distantPast
        lastThermalObservation = nil
        sessionNeedsNewSegment = false
    }

    private func recordSample(_ snapshot: PowerSnapshot) {
        guard var session = currentSession else { return }

        session.recordPercent(snapshot.percent)
        session.totals = energy.totals
        if let inputWatts = snapshot.inputWatts {
            session.peakInputWatts = max(session.peakInputWatts, inputWatts)
        }
        if let batteryWatts = snapshot.batteryWatts {
            session.peakBatteryWatts = max(session.peakBatteryWatts, batteryWatts)
        }
        if let temperature = snapshot.batteryTemperature {
            session.peakBatteryTemperature = max(session.peakBatteryTemperature ?? temperature, temperature)
        }
        // The adapter identifies itself a beat after the plug event, so the name
        // is filled in whenever it first becomes available.
        if session.adapterName == nil { session.adapterName = snapshot.adapterName }
        if session.adapterRatedWatts == nil { session.adapterRatedWatts = snapshot.adapterRatedWatts }
        if let previous = lastThermalObservation {
            let interval = snapshot.date.timeIntervalSince(previous.date)
            if interval > 0,
               interval <= Self.maximumContinuousSampleInterval,
               previous.wasThrottling {
                session.throttledSeconds += interval
            }
        }
        lastThermalObservation = (snapshot.date, thermal.state.isThrottling)

        if snapshot.date.timeIntervalSince(lastSampleWrite) >= SessionStore.sampleInterval {
            lastSampleWrite = snapshot.date
            session.samples.append(ChargeSample(offset: snapshot.date.timeIntervalSince(session.start),
                                                inputWatts: snapshot.inputWatts,
                                                batteryWatts: snapshot.batteryWatts,
                                                percent: snapshot.percent,
                                                batteryTemperature: snapshot.batteryTemperature,
                                                hottestTemperature: snapshot.hottestSensor?.value,
                                                throttled: thermal.state.isThrottling,
                                                startsNewSegment: sessionNeedsNewSegment ? true : nil))
            sessionNeedsNewSegment = false
            // A very long charge is thinned in place: every other point goes, which
            // halves the resolution without losing the shape of the curve.
            if session.samples.count > SessionStore.sampleLimit {
                var startsNewSegment = false
                session.samples = session.samples.enumerated().compactMap { index, sample in
                    // A discarded boundary still applies to the next retained
                    // point; thinning must not reconnect a known sampling gap.
                    startsNewSegment = startsNewSegment || sample.startsNewSegment == true
                    guard index.isMultiple(of: 2) else { return nil }
                    var retained = sample
                    if startsNewSegment { retained.startsNewSegment = true }
                    startsNewSegment = false
                    return retained
                }
            }
        }
        currentSession = session
    }

    private func closeSessionIfNeeded() {
        guard var session = currentSession else { return }
        // The end is the last moment the charger was actually seen, not now. Unplug
        // the phone while the app is suspended and the next tick after it wakes is
        // the first that knows — dating the end from that tick would stretch every
        // such session across however long the app was away.
        session.end = max(lastConnectedObservation ?? snapshot.date, session.start)
        lastConnectedObservation = nil
        session.totals = energy.totals
        currentSession = nil
        lastThermalObservation = nil
        sessionNeedsNewSegment = false
        energy.reset()
        sessionTotals = EnergyTotals()
        if Self.isWorthKeeping(session) {
            sessions.insert(session, at: 0)
        }
        // Persist either way: the periodic save wrote this session while it was
        // open, so the file has to be rewritten even when it is being discarded.
        persist()
    }

    /// A stretch of being plugged in that moved no energy is a cable reseat, or a
    /// phone sitting at 100 %, not a charge worth keeping.
    private static func isWorthKeeping(_ session: ChargeSession) -> Bool {
        session.totals.inputWattHours > 0.001
            || session.totals.batteryWattHours > 0.001
            || (session.gainedPercent ?? 0) > 0
    }

    private func persist() {
        guard isLoaded else { return }
        lastPersist = .now
        saveSessions(sessions + (currentSession.map { [$0] } ?? []))
    }

    func retrySavingHistory() {
        guard isLoaded else { return }
        persist()
    }

    private func saveSessions(_ sessions: [ChargeSession]) {
        storeOperationGeneration &+= 1
        let generation = storeOperationGeneration
        store.save(sessions) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, generation == self.storeOperationGeneration else { return }
                switch result {
                case .saved:
                    self.historyStorageState = .ready
                    self.historyStorageDetail = ""
                case .backupFailed(let reason):
                    self.historyStorageState = .backupFailed
                    self.historyStorageDetail = reason
                    self.appendDiagnosticEvent("history saved, backup failed: \(reason)")
                case .failed(let reason):
                    self.historyStorageState = .saveFailed
                    self.historyStorageDetail = reason
                    self.appendDiagnosticEvent("history save failed: \(reason)")
                }
            }
        }
    }

    func deleteSession(_ session: ChargeSession) {
        sessions.removeAll { $0.id == session.id }
        persist()
    }

    func deleteAllSessions() {
        sessionLoadGeneration &+= 1
        isLoaded = true
        sessions.removeAll()
        currentSession = nil
        lastThermalObservation = nil
        sessionNeedsNewSegment = false
        energy.reset()
        sessionTotals = EnergyTotals()
        // Save an empty valid primary and backup. Removing only the primary
        // would resurrect the old backup on the next launch.
        saveSessions([])
    }

    // MARK: Rate estimate

    private func breakSampleContinuity() {
        chargeForecastTracker.reset()
        if chargeForecast != nil { chargeForecast = nil }
        levelRateTracker.reset()
        levelRateCheck = nil
        islandTelemetryTracker.breakContinuity()
        energy.breakContinuity()
        if currentSession != nil { sessionNeedsNewSegment = true }
        lastThermalObservation = nil
        percentLog.removeAll()
        lastChargingFlag = nil
        rateEstimateWatts = nil
    }

    private func updateChargeForecast(_ snapshot: PowerSnapshot) {
        let next = chargeForecastTracker.observe(
            date: snapshot.date, percent: snapshot.percent,
            connected: snapshot.externalConnectionObservation,
            charging: snapshot.isCharging && !snapshot.isChargingOnHold
        )
        if next != chargeForecast { chargeForecast = next }
    }

    /// Tracks 1 % transitions and converts the slope into watts. Two transitions
    /// are needed because the first sample lands mid-percent.
    private func updateRateEstimate(_ snapshot: PowerSnapshot) {
        levelRateTracker.observe(date: snapshot.date, percent: snapshot.percent,
                                 watts: snapshot.batteryWatts,
                                 charging: snapshot.externalConnectionObservation == true && snapshot.isCharging,
                                 pack: batteryWattHours)
        let check = levelRateTracker.result
        if check != levelRateCheck { levelRateCheck = check }
        guard snapshot.externalConnectionObservation != nil,
              let percent = snapshot.percent else {
            percentLog.removeAll()
            lastChargingFlag = nil
            rateEstimateWatts = nil
            return
        }
        if lastChargingFlag != snapshot.isCharging {
            lastChargingFlag = snapshot.isCharging
            percentLog.removeAll()
            rateEstimateWatts = nil
        }
        if let last = percentLog.last,
           snapshot.date.timeIntervalSince(last.date) > Self.rateEstimateMaximumAge {
            percentLog = [(snapshot.date, percent)]
            rateEstimateWatts = nil
            return
        }
        if percentLog.last?.percent != percent {
            percentLog.append((snapshot.date, percent))
            if percentLog.count > 7 { percentLog.removeFirst(percentLog.count - 7) }
        }
        guard percentLog.count >= 3,
              let first = percentLog.first,
              let last = percentLog.last,
              abs(last.percent - first.percent) >= 2 else {
            rateEstimateWatts = nil
            return
        }
        let hours = last.date.timeIntervalSince(first.date) / 3600
        guard hours > 0 else { return }
        rateEstimateWatts = Double(last.percent - first.percent) / 100 * batteryWattHours / hours
    }

    // MARK: Headline

    /// The number on the dial and the caption under it.
    ///
    /// This lives here rather than in `PowerSnapshot` because the last fallback —
    /// the %-rate estimate — is the monitor's, not the snapshot's: it is derived
    /// from how the percentage moved across several snapshots. `PowerSnapshot` used
    /// to carry a `primaryWatts` that answered a simpler version of the same
    /// question, which nothing called, while `DashboardView` open-coded this. One
    /// answer, in the layer that can actually give it.
    var headline: (watts: Double, caption: LocalizedStringResource)? {
        guard snapshot.externalConnectionObservation != nil else { return nil }
        if snapshot.externalConnected {
            let power = snapshot.chargingPower
            if let watts = power.watts, !power.isBatterySide {
                // Written out rather than as a ternary in the tuple. The string
                // extractor took only the first branch there — "from charger" never
                // reached the catalog and the dial's caption fell back to English on
                // every wired charge. `Text` and `LocalizedStringResource` literals
                // want to be at their own return site.
                if snapshot.isWirelessInput { return (watts, "at charging coil") }
                return (watts, "at phone port")
            }
            // Wireless charging has no input-current sensor — the PMU exposes the
            // coil voltage and nothing to multiply it by — so rather than reading
            // "no reading" while the phone is visibly charging, the dial drops to
            // the battery side and says so. A measured zero is still a reading: a
            // phone sitting at 100 % on a charger is genuinely taking nothing.
            if let watts = power.watts { return (watts, "into battery") }
            return nil
        }
        if let watts = snapshot.batteryWatts, watts != 0 { return (abs(watts), "drawn from battery") }
        if let watts = rateEstimateWatts { return (abs(watts), "from battery (%-rate estimate)") }
        return nil
    }

    // MARK: Diagnostics

    private func collectDiagnostics() {
        var lines: [String] = []
        lines.append("IOKit: \(ioKitAvailable ? "loaded" : "unavailable")")
        lines.append("HID sensors: \(hidServiceCount.map { "\($0) services" } ?? "unavailable")")
        lines.append("BatteryCenter: \(batteryCenter.status) via \(batteryCenter.controllerOrigin)")
        lines.append("Device: \(Self.machineIdentifier)")
        #if targetEnvironment(simulator)
        lines.append("Simulator: IOKit reads the Mac's battery, HID sensors are absent.")
        #endif
        diagnostics = lines
    }

    private func updateBatteryLevelDiagnostics(_ reading: SystemBatteryLevelReader.Reading?) {
        let oldPercent = snapshot.percent
        let oldSource = batteryLevelSource
        let candidates = BatteryLevelCandidates(mobileGestaltPercent: reading?.mobileGestaltPercent,
                                               powerSourcePercent: reading?.powerSourcePercent,
                                               uiDevicePercent: reading?.uiDevicePercent)
        if candidates != latestBatteryLevelCandidates {
            latestBatteryLevelCandidates = candidates
            batteryLevelCandidates = candidates.formatted
        }
        guard let reading else {
            batteryLevelSource = "unavailable"
            batteryLevelSampledAt = .now
            if oldSource != batteryLevelSource {
                appendDiagnosticEvent("battery level unavailable")
            }
            return
        }

        batteryLevelSource = reading.source.rawValue
        batteryLevelSampledAt = reading.sampledAt

        if oldPercent != reading.percent || oldSource != batteryLevelSource {
            batteryLevelChangedAt = reading.sampledAt
            appendDiagnosticEvent(
                "battery \(oldPercent.map(String.init) ?? "—")% -> \(reading.percent)% "
                    + "via \(batteryLevelSource) [\(batteryLevelCandidates)]"
            )
        }
    }

    private func appendDiagnosticEvent(_ message: String) {
        ProblemReportRecorder.shared.record("monitor", message)
        diagnosticEvents.append("\(Formatting.timestamp(.now))  \(message)")
        if diagnosticEvents.count > 120 {
            diagnosticEvents.removeFirst(diagnosticEvents.count - 120)
        }
    }

    private func recordSampleTiming(_ raw: SensorProbe.Sample, publishedAt: Date) {
        let gap = lastPublishedSampleAt.map { publishedAt.timeIntervalSince($0) }
        lastPublishedSampleAt = publishedAt
        let trace = SampleTimingTrace(tick: tick,
                                      startedAt: raw.startedAt,
                                      cpuSampledAt: raw.cpuSampledAt,
                                      cpuIntervalSeconds: raw.cpuIntervalSeconds,
                                      finishedAt: raw.finishedAt,
                                      publishedAt: publishedAt,
                                      elapsedMilliseconds: raw.elapsedMilliseconds,
                                      cpuUsagePercent: raw.cpuUsagePercent)
        MonitoringTrace.append(trace, to: &recentSampleTimings, limit: Self.timingTraceLimit)
        if let gap, gap > 2.5 {
            appendDiagnosticEvent("sampling gap=\(String(format: "%.2f", gap))s "
                + "probeMs=\(String(format: "%.0f", raw.elapsedMilliseconds))")
            if gap > 30, let context = samplingGapContext?() {
                ProblemReportRecorder.shared.record("coexistence", "sampling resumed after \(String(format: "%.1f", gap))s; \(context)")
            }
        }
        if let cpuInterval = raw.cpuIntervalSeconds, cpuInterval > 5 {
            appendDiagnosticEvent("CPU window reset after \(String(format: "%.2f", cpuInterval))s gap")
        }
        if raw.elapsedMilliseconds > 1_000 {
            appendDiagnosticEvent("slow sensor probe=\(String(format: "%.0f", raw.elapsedMilliseconds))ms")
        }
    }

    private func recordActivityUpdate(_ trace: LiveActivityUpdateTrace) {
        let timing = ActivityTimingTrace(sampledAt: trace.sampledAt,
                                         enqueuedAt: trace.enqueuedAt,
                                         startedAt: trace.startedAt,
                                         finishedAt: trace.finishedAt,
                                         returned: trace.returned)
        MonitoringTrace.append(timing, to: &recentActivityUpdates, limit: Self.timingTraceLimit)
        let queueMs = timing.queueMilliseconds
        let activityMs = timing.activityMilliseconds
        if !trace.returned || queueMs > 2_000 || activityMs > 2_000 {
            appendDiagnosticEvent("Live Activity update \(trace.returned ? "slow" : "timeout") "
                + "queueMs=\(String(format: "%.0f", queueMs)) "
                + "activityMs=\(String(format: "%.0f", activityMs))")
        }
    }

    /// Capture both copies of each named rail, not just the first one used by the
    /// current formula. iPhone19,7 reports duplicate VQ0u/IQ0u sensors and four
    /// gas gauges; a single final snapshot cannot explain an earlier 45 W vs
    /// 21 W disagreement. Unknown QQ0u/WQ0u rails are recorded but never treated
    /// as power until their meaning is verified against a paired meter sample.
    private func recordElectricalEvidence(_ sample: PowerSnapshot) {
        guard sample.externalConnected else { return }
        let selected = sample.chargingPower
        var trace = ElectricalEvidenceTrace(date: sample.date,
                                            isCharging: sample.isCharging,
                                            inputWatts: sample.inputWatts,
                                            batteryWatts: sample.batteryWatts,
                                            shownWatts: selected.watts,
                                            shownIsBatterySide: selected.isBatterySide,
                                            thermalState: thermal.state.rawValue,
                                            partialInputWatts: sample.partialInputWatts)
        for reading in sample.sensors {
            trace.capture(name: reading.name, index: reading.index, value: reading.value)
        }
        MonitoringTrace.append(trace, to: &recentElectricalEvidence, limit: Self.timingTraceLimit)
        if sample.date.timeIntervalSince(lastElectricalEvidenceWrite) >= 10 {
            lastElectricalEvidenceWrite = sample.date
            ProblemReportRecorder.shared.recordElectrical(trace)
        }
    }

    private static func epoch(_ date: Date) -> String {
        String(format: "%.3f", date.timeIntervalSince1970)
    }

    /// A local-only report the user can explicitly export from Settings. It avoids
    /// serial numbers and identifiers while retaining enough source detail to tell
    /// a frozen UIKit level from a stopped sampling loop.
    var diagnosticReport: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        let gaugeDescription = snapshot.batteryGaugeSummary.map {
            "n=\($0.count) min=\(String(format: "%.1f", $0.minimum)) "
                + "median=\(String(format: "%.1f", $0.median)) "
                + "max=\(String(format: "%.1f", $0.maximum))"
        } ?? "—"
        var lines = [
            "MiniWatts diagnostics",
            "Generated: \(Formatting.timestamp(.now))",
            "Version: \(version) (\(build))",
            "Device: \(Self.machineIdentifier)",
            "System: iOS \(UIDevice.current.systemVersion)",
            "Battery: \(snapshot.percent.map(String.init) ?? "—")% via \(batteryLevelSource)",
            "Battery candidates: \(batteryLevelCandidates)",
            "Battery sampled: \(batteryLevelSampledAt.map(Formatting.timestamp) ?? "—")",
            "Battery last changed: \(batteryLevelChangedAt.map(Formatting.timestamp) ?? "—")",
            "History storage: \(historyStorageState)",
            "History storage detail: \(historyStorageDetail.isEmpty ? "—" : historyStorageDetail)",
            "Snapshot: \(Formatting.timestamp(snapshot.date))",
            "Snapshot age: \(String(format: "%.2f s", Date.now.timeIntervalSince(snapshot.date)))",
            "CPU sampled: \(cpuSampledAt.map(Self.epoch) ?? "—")",
            "CPU interval: \(cpuIntervalSeconds.map { String(format: "%.2f s", $0) } ?? "—")",
            "CPU sample age: \(cpuSampledAt.map { String(format: "%.2f s", Date.now.timeIntervalSince($0)) } ?? "—")",
            "Network interfaces: \(latestNetworkInterfaceNames.joined(separator: ", "))",
            "Network interval: \(latestNetworkInterval.map { String(format: "%.2f s", $0) } ?? "—")",
            "Download bytes/s: \(snapshot.downloadBytesPerSecond.map { String(format: "%.0f", $0) } ?? "—")",
            "Upload bytes/s: \(snapshot.uploadBytesPerSecond.map { String(format: "%.0f", $0) } ?? "—")",
            "Live Activity: \(liveActivityRecoveryStatus)",
            "Live Activity detail: \(liveActivityRecoveryDetail)",
            "Live Activity system state: \(liveActivityController.diagnosticSummary)",
            "Live Activity content: \(liveActivityController.contentDiagnosticSummary)",
            "Island telemetry: \(liveActivityController.telemetry.map { String(describing: $0) } ?? "—")",
            "Island temperature trends enabled: \(liveActivityShowsTemperatureTrend)",
            "Temperature history: \(temperatureHistory.records.count) frames, \(temperatureHistory.storageState), \(temperatureHistory.storageDetail)",
            "External power: \(snapshot.externalConnectionObservation.map(String.init) ?? "unknown")",
            "Charging: \(snapshot.isCharging)",
            "Input watts: \(snapshot.inputWatts.map { String(format: "%.3f", $0) } ?? "—")",
            "Input rail: Charger VQ0u × abs(Charger IQ0u); sign and path unverified on this model",
            "USB selected: V=\(snapshot.usbInputVoltage.map { String(format: "%.3f", $0) } ?? "—") "
                + "I=\(snapshot.usbInputCurrent.map { String(format: "%.3f", $0) } ?? "—")",
            "Battery watts: \(snapshot.batteryWatts.map { String(format: "%.3f", $0) } ?? "—")",
            "High-power half-reading caution: \(mayReadHalfInput)",
            "Level/cell check (unvalidated): \(levelRateCheck.map { "ratio=\($0.ratio), levelW=\($0.levelWatts), cellW=\($0.cellWatts), rise=\($0.percentRise)%, span=\($0.seconds)s, pack=\($0.packWattHours)Wh" } ?? "unavailable")",
            "Battery gauge: \(gaugeDescription) (display uses registry temperature or live battery-zone median; raw maximum retained)",
            "Thermal state: \(thermal.state.rawValue)",
            "Sampling task: \(task == nil ? "not scheduled" : "scheduled (not proof of execution)")",
            "Sampling fallback: \(isUsingFallbackSampling); primaryInFlight=\(samplingCoordinator.primaryReadInFlight) fallbackInFlight=\(samplingCoordinator.fallbackReadInFlight)",
            "Primary probe: \(probe.progress.diagnostic)",
            "Fallback probe: \(fallbackProbe.progress.diagnostic)",
            "",
            "# Recent electrical evidence (alternate rails are unvalidated; indices identify duplicate sensors)"
        ]
        lines.append(contentsOf: recentElectricalEvidence.suffix(45).map { $0.formatted })
        lines.append("")
        lines.append("# Probe availability")
        lines.append(contentsOf: diagnostics)
        lines.append("")
        lines.append("# Recent events")
        lines.append(contentsOf: diagnosticEvents)
        lines.append("")
        lines.append("# Recent sample timing (Unix seconds; latest 45)")
        lines.append(contentsOf: recentSampleTimings.suffix(45).map { $0.formatted })
        lines.append("")
        lines.append("# Recent ActivityKit update timing (return is not render confirmation)")
        lines.append(contentsOf: recentActivityUpdates.suffix(45).map { $0.formatted })
        lines.append("")
        lines.append("# Live sensors")
        lines.append(contentsOf: snapshot.sensors.sorted { ($0.name, $0.index) < ($1.name, $1.index) }
            .map { "[\($0.index)] \($0.name) key=\($0.key.isEmpty ? "—" : $0.key) = \($0.formatted)" })
        lines.append("")
        lines.append("# Same-key sensor comparison (experimental; displayed values are unchanged)")
        let copyAudit = SensorCopyAudit(readings: snapshot.sensors)
        if copyAudit.comparisons.isEmpty {
            lines.append("No duplicate nonempty keys of the same sensor type in this snapshot")
        } else {
            for group in copyAudit.comparisons {
                let copies = group.copies.map { "[\($0.index)]=\(String(format: "%.3f", $0.value))" }
                    .joined(separator: ", ")
                lines.append("key=\(group.key) kind=\(group.kind.rawValue) copies=\(copies) mean=\(String(format: "%.3f", group.average))")
            }
        }
        lines.append("USB power from candidate averaged copies: \(copyAudit.candidateUSBWatts.map { String(format: "%.3f W", $0) } ?? "unavailable"); not a calibrated measurement")
        lines.append("")
        lines.append("# Interpretation (heuristics, not calibration)")
        if let partial = snapshot.partialInputWatts {
            lines.append("Partial input product: \(String(format: "%.3f", partial)) W; excluded from integration and input-derived values; complete input unknown")
        }
        for exclusion in snapshot.temperatureExclusions {
            let raw = exclusion.reading
            lines.append("[\(raw.index)] \(raw.name) = \(raw.formatted); exclusion=\(exclusion.reason.rawValue)")
        }
        // Deliberate allowlist above: raw power-source dictionaries can contain
        // device/accessory identifiers and must not be copied into user reports.
        return lines.joined(separator: "\n")
    }

    /// Why the accessory list is empty, in the app's voice, for the Devices screen.
    var batteryCenterStatus: LocalizedStringResource? { batteryCenter.status.userMessage }

    /// The same thing with the failing step named, for Raw data.
    var batteryCenterDiagnostic: LocalizedStringResource? { batteryCenter.status.diagnostic }

    /// Every HID service in the system, for the debug view.
    func hidInventory() async -> [HIDSensors.ServiceInfo] {
        await probe.inventory()
    }

    private static let machineIdentifier: String = {
        // Inside a simulator `uname` reports the Mac's architecture, so the
        // simulated model identifier is taken from the environment instead.
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return "\(simulated) (simulator)"
        }
        var info = utsname()
        guard uname(&info) == 0 else { return "unknown" }
        // `info.machine` is a fixed-size C array; mirroring it avoids taking an
        // overlapping pointer to the struct that is still being written.
        return Mirror(reflecting: info.machine).children.reduce(into: "") { result, element in
            guard let byte = element.value as? Int8, byte != 0 else { return }
            result.append(Character(UnicodeScalar(UInt8(byte))))
        }
    }()
}
