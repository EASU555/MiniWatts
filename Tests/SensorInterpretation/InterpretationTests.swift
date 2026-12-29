import Foundation

@main struct InterpretationTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
    }

    static func near(_ actual: Double?, _ expected: Double, _ message: String) {
        check(actual.map { abs($0 - expected) < 0.000001 } ?? false, message)
    }

    static func temperature(_ name: String, _ value: Double, _ index: Int) -> HIDSensors.Reading {
        HIDSensors.Reading(name: name, kind: .temperature, value: value, index: index)
    }

    static func power(_ input: Double?, cell: Double?, at second: TimeInterval = 0,
                      connected: Bool? = true) -> PowerSnapshot {
        var registry: [String: Any] = ["IsCharging": true]
        if let connected { registry["ExternalConnected"] = connected }
        if let cell {
            registry["Voltage"] = 4_000
            registry["InstantAmperage"] = Int((cell / 4 * 1_000).rounded())
        }
        var rails: [HIDSensors.Reading] = []
        if let input {
            rails.append(HIDSensors.Reading(name: "Charger VQ0u", kind: .voltage, value: 10, index: 0))
            rails.append(HIDSensors.Reading(name: "Charger IQ0u", kind: .current, value: input / 10, index: 1))
        }
        return PowerSnapshot(date: Date(timeIntervalSince1970: second), registry: registry,
                             adapterDetails: ["Watts": 45], sensors: rails)
    }

    static func main() throws {
        let us = Locale(identifier: "en_US")
        let de = Locale(identifier: "de_DE")
        near(BatteryEnergyInput.parse("36.59", locale: us), 36.59, "iPad energy lost precision")
        near(BatteryEnergyInput.parse("36.59", locale: de), 36.59, "Pasted decimal was read as grouping")
        near(BatteryEnergyInput.parse(" 36,596 ", locale: de), 36.60, "Localized decimal did not round")
        near(BatteryEnergyInput.parse("40.88", locale: us), 40.88, "The old 40 Wh cap still applied")
        near(BatteryEnergyInput.parse("0.5", locale: us), 1, "The lower energy limit was not applied")
        near(BatteryEnergyInput.parse("120", locale: us), 100, "The upper energy limit was not applied")
        for invalid in ["", ".", "0", "-2", "36.5,9", "1e2", "36.59 Wh"] {
            check(BatteryEnergyInput.parse(invalid, locale: de) == nil,
                  "Invalid battery energy was saved: \(invalid)")
        }
        print("PASS: battery energy handles typed and pasted decimals without grouping ambiguity")

        for name in ["pACC MTR Temp Sensor2", "eACC MTR Temp Sensor9",
                     "ISP MTR Temp Sensor5", "PMGR die", "AMC ODTS"] {
            check(SensorCatalog.zone(for: name) == .soc, "\(name) should be classified as SoC")
        }
        check(SensorCatalog.zone(for: "FrontCameraDie") == .camera, "Front camera was filed as chassis")
        check(SensorCatalog.zone(for: "BCMLBSkin") == .surface, "Joined skin name was not recognized")
        check(SensorCatalog.zone(for: "cellular modem") == .radio, "Cellular was filed as a battery")
        check(SensorCatalog.zone(for: "gas gauge battery") == .battery, "Battery classification changed")
        let socSensors = [temperature("pACC MTR Temp Sensor2", 53, 1),
                          temperature("ISP MTR Temp Sensor5", 47, 2),
                          temperature("PMU tcal", 60, 3)]
        let socSnapshot = PowerSnapshot(sensors: socSensors)
        near(socSnapshot.socTemperature, 53, "SoC must include the live CPU cluster, not tcal")
        check(socSnapshot.hottestSensor(in: .soc)?.name == "pACC MTR Temp Sensor2",
              "SoC history must retain its actual source")
        print("PASS: SoC cluster classification, joined names and live source selection")

        let copies: [HIDSensors.Reading] = [
            .init(name: "Charger VQ0u", kind: .voltage, value: 14.935, key: "VQ0u", index: 31),
            .init(name: "Charger VQ0u", kind: .voltage, value: 14.930, key: "VQ0u", index: 45),
            .init(name: "Charger IQ0u", kind: .current, value: 0.793, key: "IQ0u", index: 56),
            .init(name: "Charger IQ0u", kind: .current, value: 0.749, key: "IQ0u", index: 71),
            .init(name: "gas gauge battery", kind: .temperature, value: 35.6, key: "TG0H", index: 91),
            .init(name: "gas gauge battery", kind: .temperature, value: 37.5, key: "TG0B", index: 102),
            .init(name: "unknown", kind: .current, value: 5, index: 1),
            .init(name: "unknown", kind: .current, value: 7, index: 2)
        ]
        let audit = SensorCopyAudit(readings: copies)
        check(audit.comparisons.count == 2, "Different keys or missing keys were treated as copies")
        near(audit.candidateUSBWatts, 11.5129575, "Same-key candidate average changed")
        let unchanged = PowerSnapshot(registry: ["ExternalConnected": true], sensors: copies)
        near(unchanged.inputWatts, 14.935 * 0.793, "Diagnostic comparison changed the displayed power")
        check(unchanged.sensors == copies, "Diagnostic comparison changed raw sensor evidence")
        print("PASS: same-key shadow comparison preserves distinct battery sensors and displayed power")

        check(HIDSensors.smcKey(0x54473042) == "TG0B", "SMC key decoding changed")
        check(HIDSensors.smcKey(1).isEmpty, "Invalid location became an SMC key")
        var level = LevelRateTracker()
        for second in 0...300 {
            level.observe(date: Date(timeIntervalSince1970: Double(second)), percent: 50 + second / 60,
                          watts: 5, charging: true, pack: 21.75)
        }
        check(level.result?.isLow == true, "Level/cell comparison did not detect the synthetic shortfall")
        level.observe(date: Date(timeIntervalSince1970: 400), percent: 56, watts: 10, charging: true, pack: 21.75)
        check(level.result == nil, "A sampling gap retained the old level comparison")
        let highProfile = PowerSnapshot(registry: ["ExternalConnected": true],
                                        adapterDetails: ["Voltage": 15_000, "Current": 3_000])
        check(highProfile.mayReadHalfInput(model: "iPhone19,7"), "18 Pro high-power caution was absent")
        check(!highProfile.mayReadHalfInput(model: "iPhone18,2"), "Caution leaked to another model")
        print("PASS: SMC identity and bounded, continuity-aware level comparison")
        let values = [38.7, 38.7, 38.7, 45.9]
        var gauges = values.enumerated().map { temperature("gas gauge battery", $0.element, $0.offset) }
        gauges.append(temperature("PMU tcal", 51.8, 10))
        let battery = PowerSnapshot(sensors: gauges)
        near(battery.batteryTemperature, 38.7, "Battery representative must be a median")
        near(battery.temperaturesByZone.first { $0.zone == .battery }?.representative,
             38.7, "Heat-map pin and battery readout disagree")
        near(battery.hottestSensor?.value, 45.9, "Hot battery outlier was silently deleted")
        near(battery.hottestSensor(in: .battery)?.value, 45.9, "Raw zone maximum changed")
        check(battery.batteryTemperatureReadings.count == 4 && battery.sensors.count == gauges.count,
              "Duplicate or calibration evidence was discarded")
        near(ChargeReading(battery).batteryTemperature, 38.7, "Compact readings did not use the representative")
        let medianFixtures: [[Double]] = [[32.1], [34, 36], [33, 35, 60]]
        for fixture in medianFixtures {
            let readings = fixture.enumerated().map { temperature("gas gauge battery", $0.element, $0.offset) }
            let snapshot = PowerSnapshot(sensors: readings)
            let expected: Double = fixture.count == 1 ? 32.1 : 35
            near(snapshot.batteryTemperature, expected, "Single/even/odd median changed")
        }
        let registryBattery = PowerSnapshot(registry: ["Temperature": 4_200], sensors: gauges)
        near(registryBattery.batteryTemperature, 42, "Registry temperature precedence changed")
        near(registryBattery.temperaturesByZone.first { $0.zone == .battery }?.representative,
             42, "Registry readout and battery pin disagree")
        check(PowerSnapshot().batteryTemperature == nil, "No battery sensor became a zero")
        print("PASS: representative medians, raw maximum, duplicate IDs and registry consistency")

        let sensors: [HIDSensors.Reading] = [
            temperature("Charger TQ2d", 99, 0), temperature("Charger TQ2j", 29, 1),
            temperature("Charger TQ0d", 96, 2), temperature("Charger TQ0j", 29, 3),
            temperature("Charger TQ0j", 61, 4), temperature("PMU tdev1", -12, 5),
            temperature("AMC ODTS", 0, 6), temperature("gas gauge battery", 39, 7),
            temperature("PMU tdie1", -12, 8), temperature("Camera die", .nan, 9)
        ]
        let warm = PowerSnapshot(registry: ["ExternalConnected": true], sensors: sensors)
        let excluded = Dictionary(uniqueKeysWithValues: warm.temperatureExclusions.map { ($0.reading.index, $0.reason) })
        check(excluded[0] == .unsupportedHotChargeDie, "Wrong-rail junction corroborated a hot die")
        check(excluded[5] == .coldDie && excluded[6] == .zero && excluded[9] == .outsideRange,
              "Temperature exclusion or indexed reason changed")
        check(excluded[2] == nil && excluded[8] == nil,
              "A backed hot die or a non-tdev negative reading was discarded")
        near(warm.hottestSensor?.value, 96, "A corroborated high temperature must remain visible")
        check(warm.sensors.count == sensors.count && warm.sensors[0].value == 99,
              "Interpretation edited raw evidence")
        let unknownConnection = PowerSnapshot(sensors: sensors)
        check(!unknownConnection.temperatureExclusions.contains { $0.reading.index == 2 },
              "An unknown connection was mistaken for a confirmed unplug")
        let unplugged = PowerSnapshot(registry: ["ExternalConnected": false], sensors: sensors)
        check(unplugged.temperatureExclusions.contains { $0.reading.index == 2 },
              "Unplugged high charge die bypassed the provisional check")
        print("PASS: provisional exclusions preserve raw evidence and same-rail corroboration")

        let partial = power(21.8, cell: 39.6)
        check(partial.inputWatts == nil, "Partial input escaped as complete input")
        near(partial.partialInputWatts, 21.8, "Partial evidence was discarded or doubled")
        check(partial.inputToCellPercent == nil && partial.notToCellWatts == nil
              && partial.adapterUtilisation == nil, "Partial input fed a derived ratio")
        let compact = ChargeReading(partial)
        near(compact.watts, 39.6, "Partial input did not fall back to the battery")
        check(compact.source == .intoBattery, "Battery fallback was labelled as port power")
        near(power(14, cell: 10).inputWatts, 14, "Normal low-power input changed")
        near(power(20, cell: 24).inputWatts, 20, "Exact 20% margin was rejected")
        near(power(5, cell: 6.5).inputWatts, 5, "Exact 1.5 W margin was rejected")
        check(power(5, cell: 6.6).inputWatts == nil, "Contradiction beyond both margins was trusted")
        near(power(-20, cell: 14).inputWatts, 20, "Personal input-sign convention changed")
        near(power(0, cell: 0).inputWatts, 0, "A genuine zero was lost")
        check(power(nil, cell: 10).partialInputWatts == nil, "Absent input invented partial evidence")
        let unknownPower = ChargeReading(power(21.8, cell: 39.6, connected: nil))
        check(unknownPower.watts == nil && unknownPower.externalConnectionObservation == nil,
              "Unknown connection lost its unavailable semantics")
        let accumulator = EnergyAccumulator()
        accumulator.add(power(21.8, cell: 39.6, at: 0))
        accumulator.add(power(21.8, cell: 39.6, at: 1))
        check(accumulator.totals.measuredInputWattHours == nil
              && accumulator.totals.inputIntegratedSeconds == 0
              && accumulator.totals.pairedIntegratedSeconds == 0,
              "Partial input entered energy or paired integration")
        near(accumulator.totals.measuredBatteryWattHours, 39.6 / 3600,
             "Excluding partial input also lost measured battery energy")
        accumulator.add(power(14, cell: 10, at: 2))
        check(accumulator.totals.inputIntegratedSeconds == 0,
              "Input integration bridged an incomplete-reading gap")
        accumulator.add(power(14, cell: 10, at: 3))
        check(accumulator.totals.inputIntegratedSeconds == 1, "Valid input did not recover")
        print("PASS: incomplete input, margins, compact source and per-channel integration gaps")

        let menu: [[String: Int]] = [
            ["Index": 1, "MaxVoltage": 9_000, "MaxCurrent": 3_000],
            ["Index": 2, "MaxVoltage": 65_535, "MaxCurrent": 65_535],
            ["Index": 3, "MaxVoltage": 0, "MaxCurrent": 3_000],
            ["Index": 4, "MaxVoltage": 5_000, "MaxCurrent": -1],
            ["Index": 5, "MaxVoltage": 5_000, "MaxCurrent": 3_000]
        ]
        let profiles = PowerSnapshot(adapterDetails: ["UsbHvcMenu": menu, "UsbHvcHvcIndex": 2])
        check(profiles.adapterProfiles.map(\.index) == [5, 1], "Invalid profile survived or valid order changed")
        check(profiles.negotiatedContract == nil, "An invalid selected profile returned through fallback")
        let sentinel = PowerSnapshot(adapterDetails: ["Voltage": 65_535, "Current": 65_535])
        check(sentinel.negotiatedContract == nil && sentinel.adapterCeilingWatts == nil
              && sentinel.adapterRatedWatts == nil, "Invalid dimensions became a 4,295 W rating")
        let valid = PowerSnapshot(adapterDetails: ["Voltage": 9_000, "Current": 3_000])
        near(valid.adapterRatedWatts, 27, "A valid negotiated fallback disappeared")
        print("PASS: invalid PD profiles and fallback rating are rejected without raw mutation")
    }
}
