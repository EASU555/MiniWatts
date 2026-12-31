import Foundation

/// One advertised USB-PD / HVC power profile from the adapter's menu.
nonisolated struct PDProfile: Identifiable, Hashable {
    /// Whether the charger holds one voltage, or lets the phone pick one in a range.
    /// Inferred from the entry's place in the menu — see `PowerSnapshot.adapterProfiles`.
    enum Kind: Hashable {
        case fixed
        /// Adjustable voltage supply, up to 20 V (USB PD 3.2).
        case sprAVS
        /// Adjustable voltage supply above 20 V.
        case eprAVS
    }

    let index: Int
    /// The voltage of a fixed profile, the top of the range of an adjustable one.
    let voltageMillivolts: Int
    let currentMilliamps: Int
    var kind: Kind = .fixed

    var id: Int { index }
    var isAdjustable: Bool { kind != .fixed }
    var volts: Double { Double(voltageMillivolts) / 1000 }
    var amps: Double { Double(currentMilliamps) / 1000 }
    var watts: Double { volts * amps }

    /// The bottom of an adjustable range comes from the USB PD standard, not from iOS,
    /// which reports the top alone.
    var label: String {
        switch kind {
        case .fixed: String(format: "%.1f V × %.2f A", volts, amps)
        case .sprAVS: String(format: "9–%.0f V × %.2f A", volts, amps)
        case .eprAVS: String(format: "15–%.0f V × %.2f A", volts, amps)
        }
    }
}

/// The voltage and current ceiling in force, as the adapter dictionary reports them.
///
/// On a fixed profile this repeats the menu entry. On an adjustable one it does not:
/// an iPhone 18 Pro on a 9–20 V entry read 18.0 V here with 17.52 V at the port.
nonisolated struct PDContract: Hashable {
    let voltageMillivolts: Int
    let currentMilliamps: Int

    var volts: Double { Double(voltageMillivolts) / 1000 }
    var amps: Double { Double(currentMilliamps) / 1000 }
    var watts: Double { volts * amps }
    var label: String { String(format: "%.1f V × %.2f A", volts, amps) }
}

/// Every temperature sensor that sits in one zone of the phone.
nonisolated struct ZoneTemperatures: Identifiable, Hashable {
    let zone: ThermalZone
    /// Every reading in the zone, hottest first, calibration constants last.
    let readings: [HIDSensors.Reading]
    /// Battery uses its representative median (or the registry when available);
    /// other zones use their live maximum. Raw hot outliers are not discarded.
    let representative: Double?

    var id: ThermalZone { zone }
}

/// Interpretation heuristics are visible, not a silent deletion of sensor data.
/// Adapted from upstream v1.5.1; they are not validated calibration on every model.
nonisolated struct TemperatureExclusion: Identifiable, Hashable {
    enum Reason: String, Hashable {
        case outsideRange, zero, coldDie, unsupportedHotChargeDie

        var explanation: LocalizedStringResource {
            switch self {
            case .outsideRange: "Outside the supported Celsius range."
            case .zero: "Exactly zero; this may be an inactive sensor."
            case .coldDie: "PMU tdev below -10 °C; sensor interpretation needs verification."
            case .unsupportedHotChargeDie: "High charge-IC die reading without a matching warm junction."
            }
        }
    }

    let reading: HIDSensors.Reading
    let reason: Reason
    var id: String { "\(reading.index)#\(reading.name)" }
}

/// One reading of everything the app can learn about power, merged from five sources:
/// - `systemBatteryPercent`: a directly reported iOS battery percentage
/// - `registry`:   IOKit `IOPMPowerSource` (complete on the simulator, two keys on iOS)
/// - `powerSource`: powerd's battery description
/// - `adapterDetails`: powerd's adapter description, including the PD profile menu
/// - `sensors`: PMU / charger readings from `IOHIDEventSystemClient`
///
/// Everything derived from `sensors` is resolved once, here in `init`, and stored.
/// It used to be computed on every access, which read well but meant a SwiftUI body
/// asking for the battery temperature four times did four linear scans of forty-odd
/// readings and called `SensorCatalog.zone(for:)` — which lowercases and splits the
/// name — once per sensor per scan. At one snapshot a second and several bodies per
/// snapshot that added up to real work in the render pass. The raw dictionaries stay
/// computed: those are single hash lookups.
nonisolated struct PowerSnapshot {
    let date: Date
    let systemBatteryPercent: Int?
    /// Busy CPU time across the whole device during the latest sampling interval.
    let cpuUsagePercent: Double?
    /// Whole-device Wi-Fi/cellular traffic over the latest adjacent sample.
    let downloadBytesPerSecond: Double?
    let uploadBytesPerSecond: Double?
    let registry: [String: Any]
    let powerSource: [String: Any]?
    let adapterDetails: [String: Any]?
    let sensors: [HIDSensors.Reading]
    let chargeStatus: [String: Any]?

    // MARK: - Derived from the sensors, resolved once

    /// Every temperature sensor, in the order the services were enumerated.
    let temperatures: [HIDSensors.Reading]
    /// Temperature sensors grouped by where they sit in the phone.
    let temperaturesByZone: [ZoneTemperatures]
    /// The hottest live sensor anywhere in the phone.
    let hottestSensor: HIDSensors.Reading?
    /// Distribution of same-named battery gas-gauge sensors, if more than one
    /// exists. A large spread is evidence to inspect, not an automatic outlier.
    let batteryGaugeSummary: BatteryGaugeSummary?
    let temperatureExclusions: [TemperatureExclusion]
    let batteryTemperatureReadings: [HIDSensors.Reading]
    private let batteryMedianTemperature: Double?

    let usbInputVoltage: Double?
    let usbInputCurrent: Double?
    let wirelessInputVoltage: Double?
    let wirelessInputCurrent: Double?
    let batteryRailVoltage: Double?
    let batteryRailCurrent: Double?

    /// Power arriving from the adapter, in watts. Voltage × current at the port,
    /// or at the coil when charging wirelessly.
    ///
    /// Wireless usually stops at nil on purpose. powerd does report the pad's
    /// voltage and current, but those are the negotiated ceiling and do not move
    /// with the draw, so there is no honest input figure to put on the dial.
    let inputWatts: Double?
    /// Sensed product when contradictory cell power proves it cannot be all input.
    /// Evidence only: never multiply it to guess a complete high-power reading.
    let partialInputWatts: Double?
    /// Power crossing into (+) or out of (−) the battery, in watts.
    let batteryWatts: Double?

    private let zoneHottest: [ThermalZone: HIDSensors.Reading]

    init(date: Date = .now,
         systemBatteryPercent: Int? = nil,
         cpuUsagePercent: Double? = nil,
         downloadBytesPerSecond: Double? = nil,
         uploadBytesPerSecond: Double? = nil,
         registry: [String: Any] = [:],
         powerSource: [String: Any]? = nil,
         adapterDetails: [String: Any]? = nil,
         sensors: [HIDSensors.Reading] = [],
         chargeStatus: [String: Any]? = nil) {
        self.date = date
        self.systemBatteryPercent = systemBatteryPercent.flatMap(Self.validPercent)
        self.cpuUsagePercent = cpuUsagePercent.flatMap {
            $0.isFinite && (0...100).contains($0) ? $0 : nil
        }
        self.downloadBytesPerSecond = downloadBytesPerSecond.flatMap {
            $0.isFinite && $0 >= 0 ? $0 : nil
        }
        self.uploadBytesPerSecond = uploadBytesPerSecond.flatMap {
            $0.isFinite && $0 >= 0 ? $0 : nil
        }
        self.registry = registry
        self.powerSource = powerSource
        self.adapterDetails = adapterDetails
        let adapter = (registry["AdapterDetails"] as? [String: Any])
            ?? (registry["AppleRawAdapterDetails"] as? [String: Any])
            ?? adapterDetails
        self.adapter = adapter
        let menu = Self.parseMenu(adapter)
        adapterMenuCount = menu.count
        adapterProfiles = Self.classifyProfiles(menu)
        adapterUnreportedProfileIndices = menu.compactMap {
            $0.millivolts == 0xFFFF || $0.milliamps == 0xFFFF ? $0.index : nil
        }
        self.sensors = sensors
        self.chargeStatus = chargeStatus

        // Names repeat — an iPhone 17 reports four separate sensors all called
        // "gas gauge battery" — so first wins, which is what a linear `first(where:)`
        // over the service list used to do.
        var byName: [String: HIDSensors.Reading] = [:]
        var temperatures: [HIDSensors.Reading] = []
        var exclusions: [TemperatureExclusion] = []
        // Build same-rail junction evidence once instead of rescanning all sensors
        // for every die. A corroborating duplicate must not depend on service order.
        var junctionByRail: [String: Double] = [:]
        for reading in sensors where reading.kind == .temperature {
            if let rail = Self.chargeRail(reading.name, suffix: "j"),
               HIDSensors.plausibleCelsius.contains(reading.value) {
                junctionByRail[rail] = max(junctionByRail[rail] ?? reading.value, reading.value)
            }
        }
        let connected = Self.connectionObservation(registry: registry, powerSource: powerSource)
        for reading in sensors {
            if byName[reading.name] == nil { byName[reading.name] = reading }
            guard reading.kind == .temperature else { continue }
            if let reason = Self.temperatureExclusion(
                reading, junctionByRail: junctionByRail, connected: connected
            ) {
                exclusions.append(TemperatureExclusion(reading: reading, reason: reason))
            } else {
                temperatures.append(reading)
            }
        }
        self.temperatures = temperatures
        temperatureExclusions = exclusions
        batteryGaugeSummary = BatteryGaugeSummary(values: temperatures
            .filter { $0.name.localizedCaseInsensitiveCompare("gas gauge battery") == .orderedSame }
            .map(\.value))

        func named(_ name: String) -> Double? { byName[name]?.value }
        func rail(_ kind: HIDSensors.Kind, _ fragments: [String]) -> Double? {
            sensors.first { reading in
                reading.kind == kind && fragments.contains { reading.name.localizedCaseInsensitiveContains($0) }
            }?.value
        }

        let usbVoltage = named("Charger VQ0u") ?? rail(.voltage, ["VQ0u"])
        let usbCurrent = named("Charger IQ0u") ?? rail(.current, ["IQ0u"])
        // Matched on the rail rather than the full name: "Q1u" is the charge IC's
        // second upstream port, which is where the wireless coil lands. Naming varies
        // between phone models, and a current sensor for this rail may not exist at
        // all — on the models checked so far only the voltage is exposed.
        let coilVoltage = rail(.voltage, ["Q1u"])
        let coilCurrent = rail(.current, ["Q1u"])
        let cellCurrent = named("Charger IQ0B") ?? rail(.current, ["IQ0B"])
        let cellVoltage = named("Charger VQ0l")
            ?? named("PMU VP0u")
            ?? rail(.voltage, ["VQ0l", "VP0u"])

        usbInputVoltage = usbVoltage
        usbInputCurrent = usbCurrent
        wirelessInputVoltage = coilVoltage
        wirelessInputCurrent = coilCurrent
        batteryRailVoltage = cellVoltage
        batteryRailCurrent = cellCurrent

        let sensedInputWatts: Double?
        if let voltage = usbVoltage, let current = usbCurrent, voltage > 0.5 {
            // Input rails describe draw magnitude. Some PMU revisions expose the
            // current with the opposite sign, which used to turn charging power
            // negative even though the underlying measurement was valid.
            sensedInputWatts = voltage * abs(current)
        } else if let voltage = coilVoltage, let current = coilCurrent, voltage > 0.5 {
            sensedInputWatts = voltage * abs(current)
        } else {
            sensedInputWatts = nil
        }

        let registryVoltage = Self.int("Voltage", in: registry).map { Double($0) / 1000 }
        let registryCurrent = Self.int("InstantAmperage", in: registry).map { Double($0) / 1000 }
        if let voltage = registryVoltage, let current = registryCurrent {
            batteryWatts = voltage * current
        } else if let current = cellCurrent, let voltage = cellVoltage {
            batteryWatts = current * voltage
        } else {
            batteryWatts = nil
        }
        // Separate, asynchronously published rails can disagree a little during a
        // load step. Upstream's margins identify a large contradiction, not a scale.
        if let input = sensedInputWatts, input.isFinite,
           let cell = batteryWatts, cell.isFinite,
           cell > input * 1.2, cell - input > 1.5 {
            inputWatts = nil
            partialInputWatts = input
        } else {
            inputWatts = sensedInputWatts
            partialInputWatts = nil
        }

        // Split each unique name only once per snapshot; iOS may report the same
        // sensor name through multiple services and classification is on the UI path.
        var grouped: [ThermalZone: [HIDSensors.Reading]] = [:]
        var hottestByZone: [ThermalZone: HIDSensors.Reading] = [:]
        var hottestOverall: HIDSensors.Reading?
        var zonesByName: [String: ThermalZone] = [:]
        for reading in temperatures {
            let zone: ThermalZone
            if let cached = zonesByName[reading.name] {
                zone = cached
            } else {
                zone = SensorCatalog.zone(for: reading.name)
                zonesByName[reading.name] = zone
            }
            grouped[zone, default: []].append(reading)
            guard Self.isLiveTemperature(reading) else { continue }
            if reading.value > (hottestByZone[zone]?.value ?? -.greatestFiniteMagnitude) {
                hottestByZone[zone] = reading
            }
            if reading.value > (hottestOverall?.value ?? -.greatestFiniteMagnitude) {
                hottestOverall = reading
            }
        }
        zoneHottest = hottestByZone
        hottestSensor = hottestOverall
        let batteryReadings = (grouped[.battery] ?? []).filter(Self.isLiveTemperature)
        batteryTemperatureReadings = batteryReadings
        let median = Self.median(batteryReadings.map(\.value))
        batteryMedianTemperature = median
        let registryTemperature = Self.int("Temperature", in: registry)
            .map { Double($0) / 100 }
            .flatMap { HIDSensors.plausibleCelsius.contains($0) ? $0 : nil }
        temperaturesByZone = grouped
            .map { zone, readings in
                ZoneTemperatures(
                    zone: zone,
                    // Live readings first, hottest first within each half. A
                    // calibration constant sinking to the bottom of its own zone is
                    // the point: it is still listed, it just never leads.
                    readings: readings.sorted { left, right in
                        let leftLive = Self.isLiveTemperature(left)
                        let rightLive = Self.isLiveTemperature(right)
                        if leftLive != rightLive { return leftLive }
                        return left.value > right.value
                    },
                    representative: zone == .battery
                        ? (registryTemperature ?? median) : hottestByZone[zone]?.value
                )
            }
            .sorted { $0.zone.order < $1.zone.order }
    }

    // MARK: - Charge state

    var isCharging: Bool {
        if registry["IsCharging"] != nil { return bool("IsCharging", in: registry) }
        return bool("Is Charging", in: powerSource)
    }

    /// Nil means neither source reported a recognizable connection state. Keep
    /// that separate from a positively observed unplug throughout sampling.
    var externalConnectionObservation: Bool? {
        Self.connectionObservation(registry: registry, powerSource: powerSource)
    }

    private static func connectionObservation(registry: [String: Any], powerSource: [String: Any]?) -> Bool? {
        if let connected = Self.optionalBool("ExternalConnected", in: registry) { return connected }
        if let state = powerSource?["Power Source State"] as? String {
            switch state {
            case "AC Power": return true
            case "Battery Power": return false
            default: break
            }
        }
        return Self.optionalBool("Raw External Connected", in: powerSource)
    }

    var externalConnected: Bool { externalConnectionObservation == true }

    var fullyCharged: Bool {
        if registry["FullyCharged"] != nil { return bool("FullyCharged", in: registry) }
        if bool("Is Charged", in: powerSource) { return true }
        return externalConnected && !isCharging && (percent ?? 0) >= 100
    }

    var isFinishingCharge: Bool { bool("Is Finishing Charge", in: powerSource) }
    var lowPowerMode: Bool { bool("LPM Active", in: powerSource) }
    /// A directly reported system percentage. The app supplies its most precise
    /// available iOS reading; the extension falls back to powerd's documented
    /// percentage key. No voltage or watt-hour estimate is used here.
    var percent: Int? {
        systemBatteryPercent
            ?? int("Current Capacity", in: powerSource).flatMap(Self.validPercent)
    }

    /// e.g. "Charging On Hold". Privileged on iOS, so usually nil there.
    var chargeStatusText: String? { chargeStatus?["chargeStatus"] as? String }

    /// powerd's verdict when we can get it; otherwise the shape a hold takes from
    /// outside: plugged in, below full, not charging, and no current into the battery.
    /// That is what Optimized Battery Charging and a charge limit look like.
    var isChargingOnHold: Bool {
        if let text = chargeStatusText { return text == "Charging On Hold" }
        guard externalConnected, !isCharging, !fullyCharged,
              let level = percent, level >= 50, level < 100 else { return false }
        if let current = batteryRailCurrent { return abs(current) < 0.3 }
        return true
    }

    var holdIsInferred: Bool { chargeStatusText == nil && isChargingOnHold }

    var statusText: LocalizedStringResource {
        guard externalConnectionObservation != nil else { return "no reading" }
        if isChargingOnHold { return "Charging on hold" }
        if fullyCharged && externalConnected { return "Full" }
        if isCharging { return isFinishingCharge ? "Finishing charge" : "Charging" }
        if externalConnected { return "Plugged in, not charging" }
        return "On battery"
    }

    /// Minutes to full while charging, to empty otherwise.
    var timeRemainingMinutes: Int? {
        if let value = int("TimeRemaining", in: registry), value > 0, value != 65535 { return value }
        let key = isCharging ? "Time to Full Charge" : "Time to Empty"
        if let value = int(key, in: powerSource), value > 0 { return value }
        return nil
    }

    // MARK: - Registry electricals (simulator / macOS only)

    var registryVoltage: Double? { int("Voltage", in: registry).map { Double($0) / 1000 } }
    /// Positive while charging, negative while discharging.
    var registryCurrent: Double? { int("InstantAmperage", in: registry).map { Double($0) / 1000 } }
    var registryTemperature: Double? {
        int("Temperature", in: registry)
            .map { Double($0) / 100 }
            .flatMap { HIDSensors.plausibleCelsius.contains($0) ? $0 : nil }
    }
    var cycleCount: Int? { int("CycleCount", in: registry) }
    var designCapacity: Int? { int("DesignCapacity", in: registry) }
    var maxCapacity: Int? { int("AppleRawMaxCapacity", in: registry) ?? int("NominalChargeCapacity", in: registry) }

    var healthPercent: Double? {
        guard let maxCapacity, let designCapacity, designCapacity > 0 else { return nil }
        return Double(maxCapacity) / Double(designCapacity) * 100
    }

    // MARK: - Sensors

    /// The hottest live sensor in a zone. Nil when the zone is absent, or holds
    /// nothing but calibration constants.
    func temperature(in zone: ThermalZone) -> Double? { zoneHottest[zone]?.value }

    /// The sensor behind `temperature(in:)`, so a readout can name its own source.
    func hottestSensor(in zone: ThermalZone) -> HIDSensors.Reading? { zoneHottest[zone] }

    /// `PMU tcal` read exactly 51.8 °C in every sample taken from an iPhone 17,
    /// while each neighbouring die moved several degrees between those same
    /// samples — so it is a calibration constant, not a live temperature. It stays
    /// in the zone lists, where being flat is visible, but it is kept out of
    /// anything that ranks sensors by heat, which it would otherwise win forever.
    private static func isLiveTemperature(_ reading: HIDSensors.Reading) -> Bool {
        !reading.name.localizedCaseInsensitiveContains("tcal")
    }

    var batteryTemperature: Double? { registryTemperature ?? batteryMedianTemperature }
    var chargerTemperature: Double? { temperature(in: .charger) }
    var socTemperature: Double? { temperature(in: .soc) }

    /// True when power is arriving over the coil rather than the port.
    var isWirelessInput: Bool { (wirelessInputVoltage ?? 0) > 1 && (usbInputVoltage ?? 0) < 1 }

    // MARK: - Merged power

    var batteryVoltage: Double? { registryVoltage ?? batteryRailVoltage }
    var batteryCurrent: Double? { registryCurrent ?? batteryRailCurrent }

    /// The best honest charging-power reading for compact, live presentations.
    /// Prefer the charger-side rail, but treat a near-zero input sample during an
    /// active charge as a dropped HID event when the battery rail simultaneously
    /// reports meaningful incoming power. A real hold/full state still reports 0.
    var chargingPower: (watts: Double?, isBatterySide: Bool) {
        let batterySide = batteryWatts.map { max($0, 0) }
        if isCharging,
           let inputWatts,
           inputWatts < 0.05,
           let batterySide,
           batterySide > inputWatts {
            return (batterySide, true)
        }
        if let inputWatts { return (max(inputWatts, 0), false) }
        return (batterySide, true)
    }

    /// Share of charger-side power reaching the cell at this sample. The rest
    /// includes the phone's own load as well as conversion and cable losses; it
    /// is not a charger efficiency or a direct heat measurement.
    var inputToCellPercent: Double? {
        guard let inputWatts, inputWatts.isFinite, inputWatts > 0.5,
              let batteryWatts, batteryWatts.isFinite,
              batteryWatts >= 0, batteryWatts <= inputWatts else { return nil }
        return batteryWatts / inputWatts * 100
    }

    var notToCellWatts: Double? {
        guard let inputWatts, inputWatts.isFinite, inputWatts > 0.5,
              let batteryWatts, batteryWatts.isFinite,
              batteryWatts >= 0, batteryWatts <= inputWatts else { return nil }
        return inputWatts - batteryWatts
    }

    // MARK: - Adapter

    // Immutable per sample. Reading the same profile from several panels must
    // not re-bridge the raw dictionaries or sort the menu on each access.
    let adapter: [String: Any]?
    let adapterProfiles: [PDProfile]
    private let adapterMenuCount: Int
    private typealias MenuEntry = (index: Int, millivolts: Int, milliamps: Int)

    var adapterName: String? {
        (adapter?["Name"] as? String) ?? (adapter?["Description"] as? String)
    }

    var adapterManufacturer: String? { adapter?["Manufacturer"] as? String }
    var adapterModel: String? { adapter?["Model"].map { String(describing: $0) } }
    var adapterSerial: String? { adapter?["SerialString"] as? String }
    var adapterIsWireless: Bool { bool("IsWireless", in: adapter) || isWirelessInput }

    /// This is a model/profile caution, not proof that the current sample is half.
    func mayReadHalfInput(model: String) -> Bool {
        model.hasPrefix("iPhone19,") && externalConnectionObservation == true
            && !adapterIsWireless && (activeProfile?.watts ?? negotiatedContract?.watts ?? 0) > 30
    }

    /// Millivolts the adapter reports. Wired chargers use `Voltage`; the wireless
    /// ones seen so far use `AdapterVoltage`.
    var adapterVoltageMillivolts: Int? {
        if let value = int("Voltage", in: adapter), value > 0, value != 0xFFFF { return value }
        guard let value = int("AdapterVoltage", in: adapter), value > 0, value != 0xFFFF else { return nil }
        return value
    }

    var adapterCurrentMilliamps: Int? { int("Current", in: adapter) }

    /// The adapter's negotiated ceiling, from its own voltage and current.
    ///
    /// Not a live measurement, and it must not be shown as one. Two MagSafe samples
    /// minutes apart both read 6800 mV × 661 mA while the current into the cell
    /// fell from 0.76 A to 0.51 A; over USB-C the same pair reads exactly the
    /// `UsbHvcMenu` profile's MaxVoltage × MaxCurrent — 5 V × 3 A — while the phone
    /// was drawing 3.9 W.
    var adapterCeilingWatts: Double? { negotiatedContract?.watts }

    /// Preserve the source. An agreed limit cannot establish the adapter's rating.
    var reportedAdapterWatts: Double? {
        guard let watts = int("Watts", in: adapter), watts > 0, watts != 0xFFFF else { return nil }
        return Double(watts)
    }

    /// Historical scale used by the dial and saved sessions.
    var adapterRatedWatts: Double? { reportedAdapterWatts ?? adapterCeilingWatts }

    var adapterSource: String? {
        if let text = adapter?["Source"] as? String { return text }
        if let number = adapter?["Source"] as? NSNumber { return "Source \(number.intValue)" }
        if adapterIsWireless { return "Wireless" }
        return externalConnected ? "USB-C" : nil
    }

    var adapterPowerTier: Int? { int("AdapterPowerTier", in: adapter) }

    /// The adapter's PD menu in the charger's own order, unedited.
    private static func parseMenu(_ adapter: [String: Any]?) -> [MenuEntry] {
        guard let menu = adapter?["UsbHvcMenu"] as? [[String: Any]] else { return [] }
        return menu.enumerated().compactMap { offset, entry in
            guard let voltage = int("MaxVoltage", in: entry),
                  let current = int("MaxCurrent", in: entry) else { return nil }
            return (int("Index", in: entry) ?? offset, voltage, current)
        }
        .sorted { $0.index < $1.index }
    }

    /// Every profile the adapter advertised with a voltage and a current.
    ///
    /// iOS lists an adjustable supply (AVS) by the top of its range, so it looks like
    /// one more fixed profile: an iPhone 18 Pro listed 5, 9, 12, 15 and 20 V, then a
    /// second 20 V, and was running that one at 18 V (PR #38). Nothing marks it. What
    /// gives it away is the order USB PD prescribes:
    ///
    /// - Up to 20 V, fixed profiles come first, rising, one per voltage. A 15 or 20 V
    ///   entry that does not rise, or that follows an adjustable one, is an SPR AVS —
    ///   those two are the only tops the standard gives it.
    /// - Above 20 V the list starts over, fixed profiles first again. So a 28 V entry
    ///   after an adjustable one is still fixed; only a repeat is an EPR AVS. No menu
    ///   with an entry above 20 V has been seen on iOS, so this half is the standard's
    ///   word alone.
    ///
    /// The voltage of the moment is deliberately not used. It would find nothing the
    /// order misses, and an index that changes one tick before the voltage would turn
    /// a fixed profile into an adjustable one for that tick.
    private static func classifyProfiles(_ adapterMenu: [MenuEntry]) -> [PDProfile] {
        var highestFixed = 0
        var pastFixed = false
        var profiles: [PDProfile] = []
        for entry in adapterMenu {
            // All bits set is a placeholder: see `adapterUnreportedProfileIndices`.
            // Drawn as numbers it read "65.5 V × 65.53 A, 4295 W".
            if entry.millivolts == 0xFFFF || entry.milliamps == 0xFFFF {
                pastFixed = true
                continue
            }
            guard entry.millivolts > 0, entry.milliamps > 0 else { continue }

            let rises = entry.millivolts > highestFixed
            let kind: PDProfile.Kind
            if entry.millivolts > 20_000 {
                kind = rises ? .fixed : .eprAVS
            } else if pastFixed || !rises, entry.millivolts == 15_000 || entry.millivolts == 20_000 {
                kind = .sprAVS
                pastFixed = true
            } else {
                kind = .fixed
            }
            if kind == .fixed { highestFixed = max(highestFixed, entry.millivolts) }
            profiles.append(PDProfile(index: entry.index,
                                      voltageMillivolts: entry.millivolts,
                                      currentMilliamps: entry.milliamps,
                                      kind: kind))
        }
        return profiles.sorted {
            ($0.voltageMillivolts, $0.isAdjustable ? 1 : 0, $0.index)
                < ($1.voltageMillivolts, $1.isAdjustable ? 1 : 0, $1.index)
        }
    }

    /// The menu entries iOS lists as 65535 mV × 65535 mA, by index.
    ///
    /// Most likely adjustable supplies, and most likely PPS: an iPhone 18 Pro lists an
    /// AVS with its top voltage instead (PR #38). That is inferred, not read. The menu's two keys can only describe a fixed
    /// profile, one voltage and one current, and an adjustable one is a range. Both
    /// iPhone 18 Pro Max dumps in #16 came from a 45 W charger that listed its five
    /// fixed profiles and then two of these; USB PD always puts adjustable supplies
    /// after the fixed ones. Which kind each is, and its range, iOS does not say.
    let adapterUnreportedProfileIndices: [Int]

    /// True when the phone's active profile is one of `adapterUnreportedProfileIndices`.
    ///
    /// No dump has been taken in that state, so nothing is known about what the rest
    /// of the adapter dictionary says then — whether `AdapterVoltage` follows the
    /// voltage the phone asks for, or stays put. On an adjustable supply the phone
    /// sets the voltage as it charges, so the cable figures, which need either a
    /// fixed contract voltage or a supply that holds still, are withheld.
    var isOnUnreportedProfile: Bool {
        guard let active = negotiatedProfileIndex else { return false }
        return adapterUnreportedProfileIndices.contains(active)
    }

    /// The menu index the phone is using, as the adapter dictionary reports it.
    var negotiatedProfileIndex: Int? { int("UsbHvcHvcIndex", in: adapter) }

    /// The menu entry in use. Nil when the active one is listed without a voltage.
    var activeProfile: PDProfile? {
        guard let active = negotiatedProfileIndex else { return nil }
        return adapterProfiles.first { $0.index == active }
    }

    /// The voltage and current agreed on. The adapter's own fields come before the
    /// menu, which for an adjustable profile only has the top of the range.
    var negotiatedContract: PDContract? {
        if let voltage = adapterVoltageMillivolts, let current = adapterCurrentMilliamps,
           Self.validProfile(voltage: voltage, current: current) {
            return PDContract(voltageMillivolts: voltage, currentMilliamps: current)
        }
        // An AVS maximum alone cannot tell us the current setpoint.
        guard let profile = activeProfile, !profile.isAdjustable else { return nil }
        return PDContract(voltageMillivolts: profile.voltageMillivolts, currentMilliamps: profile.currentMilliamps)
    }

    /// Whether a wired adapter negotiated over USB Power Delivery. Nil when there is no
    /// wired adapter, or nothing that says.
    ///
    /// Every PD charger in the dumps so far is described as "pd charger", an iPhone 11
    /// on a USB-A one as "usb charger" — with a one-line menu of its own, so having a
    /// menu settles nothing.
    var usesPowerDelivery: Bool? {
        guard externalConnected, !adapterIsWireless, let adapter else { return nil }
        let description = (adapter["Description"] as? String)?.lowercased() ?? ""
        if description.hasPrefix("pd") || adapterMenuCount > 1 { return true }
        return description.hasPrefix("usb") ? false : nil
    }


    /// Compare the port with the negotiated voltage only when it is known.
    var inputVoltageDropVolts: Double? {
        guard !adapterIsWireless, !isOnUnreportedProfile,
              let measured = usbInputVoltage, measured > 0.5,
              let contract = negotiatedContract else { return nil }
        return contract.volts - measured
    }

    /// A moving setpoint or a partial current reading can mimic a weak supply.
    var isInputSagging: Bool {
        guard activeProfile?.isAdjustable != true, partialInputWatts == nil,
              let drop = inputVoltageDropVolts, let contract = negotiatedContract,
              let current = usbInputCurrent, current > 0 else { return false }
        // The selected index and agreed voltage may update on different ticks.
        if let profile = activeProfile, profile.voltageMillivolts != contract.voltageMillivolts {
            return false
        }
        return drop / contract.volts >= 0.05 && current / contract.amps < 0.6
    }

    /// How much of the adapter's rating is actually being used, 0…1.
    var adapterUtilisation: Double? {
        guard let inputWatts, let rated = reportedAdapterWatts, rated > 0 else { return nil }
        return min(inputWatts / rated, 1)
    }

    // MARK: - Helpers

    private static func validProfile(voltage: Int, current: Int) -> Bool {
        voltage > 0 && current > 0 && voltage != 0xFFFF && current != 0xFFFF
    }

    private static func median(_ values: [Double]) -> Double? {
        let sorted = values.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return nil }
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    private static func chargeRail(_ name: String, suffix: Character) -> String? {
        let name = name.lowercased()
        guard name.contains("charger"), let prefix = name.range(of: "tq") else { return nil }
        let tail = name[prefix.upperBound...]
        let digits = tail.prefix(while: \.isNumber)
        let rest = tail.dropFirst(digits.count)
        guard !digits.isEmpty, rest.first == suffix,
              !(rest.dropFirst().first?.isLetter ?? false) else { return nil }
        return String(digits)
    }

    private static func temperatureExclusion(
        _ reading: HIDSensors.Reading,
        junctionByRail: [String: Double],
        connected: Bool?
    ) -> TemperatureExclusion.Reason? {
        guard HIDSensors.plausibleCelsius.contains(reading.value) else { return .outsideRange }
        if reading.value == 0 { return .zero }
        let name = reading.name.lowercased()
        if name.contains("tdev"), reading.value < -10 { return .coldDie }
        if let rail = chargeRail(name, suffix: "d"), reading.value > 85 {
            // Unknown connection alone must not invent an unplug. Raw evidence
            // stays available whether or not this provisional rule excludes it.
            if connected == false || (junctionByRail[rail] ?? -.infinity) < 60 {
                return .unsupportedHotChargeDie
            }
        }
        return nil
    }

    /// IOKit reports some signed 32-bit values as wrapped unsigned numbers
    /// (a −658 mA discharge arrives as 18446744073709550958).
    static func signed(_ number: NSNumber) -> Int {
        let value = number.int64Value
        if value > Int64(Int32.max) || value < Int64(Int32.min) {
            return Int(Int32(truncatingIfNeeded: value))
        }
        return Int(value)
    }

    private static func validPercent(_ value: Int) -> Int? {
        (0...100).contains(value) ? value : nil
    }

    private static func int(_ key: String, in dictionary: [String: Any]?) -> Int? {
        guard let dictionary, let number = dictionary[key] as? NSNumber else { return nil }
        return signed(number)
    }

    private func int(_ key: String, in dictionary: [String: Any]?) -> Int? {
        Self.int(key, in: dictionary)
    }

    private func bool(_ key: String, in dictionary: [String: Any]?) -> Bool {
        Self.optionalBool(key, in: dictionary) ?? false
    }

    private static func optionalBool(_ key: String, in dictionary: [String: Any]?) -> Bool? {
        guard let dictionary else { return nil }
        if let value = dictionary[key] as? Bool { return value }
        if let number = dictionary[key] as? NSNumber { return number.boolValue }
        return nil
    }
}
