// Run from the checkout on macOS with Xcode 26 or later:
// bash scripts/test-pd-profiles.sh
import Foundation

@main
struct PDProfileTests {
    static func snapshot(_ menu: [(Int, Int)], active: Int?, volts: Int, amps: Int, watts: Int,
                         description: String = "pd charger", port: (Double, Double)? = nil) -> PowerSnapshot {
        var adapter: [String: Any] = ["AdapterVoltage": volts, "Current": amps, "Watts": watts,
                                      "Description": description, "IsWireless": 0]
        adapter["UsbHvcHvcIndex"] = active
        // Listed backwards: the order that counts is `Index`, not the array's.
        adapter["UsbHvcMenu"] = menu.enumerated().reversed().map {
            ["Index": $0.offset, "MaxVoltage": $0.element.0, "MaxCurrent": $0.element.1]
        }
        let sensors = port.map {
            [HIDSensors.Reading(name: "Charger VQ0u", kind: .voltage, value: $0.0, index: 0),
             HIDSensors.Reading(name: "Charger IQ0u", kind: .current, value: $0.1, index: 1)]
        } ?? []
        return PowerSnapshot(registry: ["ExternalConnected": true], adapterDetails: adapter, sensors: sensors)
    }

    static func labels(_ snapshot: PowerSnapshot) -> [String] {
        snapshot.adapterProfiles.map { "\($0.index) \($0.kind) \($0.label)" }
    }

    static func expect<T: Equatable>(_ got: T, _ wanted: T, line: Int = #line) {
        precondition(got == wanted, "line \(line): got \(got), wanted \(wanted)")
    }

    static func checkLevelWindows() {
        func time(_ second: Int) -> Date { Date(timeIntervalSince1970: Double(second)) }
        func run(_ end: Int, missing: Int? = nil, measured: Double = 21) -> LevelRateTracker {
            var tracker = LevelRateTracker()
            for t in 0...end {
                tracker.observe(date: time(t), percent: 30 + t / 20,
                                watts: 18, charging: true, pack: 21.75,
                                inputWatts: t == missing ? nil : measured, profile: 3)
            }
            return tracker
        }
        expect(run(100).result, nil)
        let base = run(120)
        expect(base.result?.seconds, 100)
        expect(base.result?.percentRise, 5)
        expect(base.result?.levelWatts.rounded(), 39)
        expect(base.result?.cellWatts, 18)
        expect(base.result?.inputWatts, 21)
        expect(base.result?.inputMayBeLow, true)
        expect(run(120, measured: 45).result?.inputMayBeLow, false)
        expect(run(120, missing: 55).result?.inputWatts, nil)
        expect(run(120, missing: 55).result?.cellWatts, 18)
        expect(run(300, missing: 55).result?.inputWatts, 21)
        expect(run(120, missing: 55).result?.diagnosticLine.contains("inputW=unavailable"), true)
        // Trapezoidal means over the interval between the first and last transitions.
        var ramp = LevelRateTracker()
        for t in stride(from: 0, through: 120, by: 2) {
            ramp.observe(date: time(t), percent: 30 + t / 30, watts: Double(t) / 10,
                         charging: true, pack: 20, inputWatts: 10 + Double(t) / 10)
        }
        expect(ramp.result?.seconds, 90)
        expect(ramp.result.map { ($0.cellWatts * 100).rounded() }, 750)
        expect(ramp.result?.inputWatts.map { ($0 * 100).rounded() }, 1750)
        for mode in 0...8 {
            var test = base
            test.observe(date: time(mode == 0 ? 126 : mode == 1 ? 119 : 121),
                         percent: mode == 2 ? 38 : mode == 3 ? 35 : 36,
                         watts: 18, charging: mode != 4, pack: mode == 5 ? 20 : 21.75,
                         inputWatts: mode == 6 ? nil : 21, wireless: mode == 7, profile: mode == 8 ? 4 : 3)
            expect(test.result, nil)
        }
        var plateau = base
        for t in 121...301 {
            plateau.observe(date: time(t), percent: 36, watts: 18, charging: true, pack: 21.75, inputWatts: 21, profile: 3)
        }
        expect(plateau.result, nil)
        var hold = base
        let paused = PowerSnapshot(date: time(121), systemBatteryPercent: 36,
            registry: ["ExternalConnected": true, "IsCharging": true, "Voltage": 4000, "InstantAmperage": 4500],
            adapterDetails: ["UsbHvcHvcIndex": 3], chargeStatus: ["chargeStatus": "Charging On Hold"])
        hold.observe(paused, pack: 21.75)
        expect(hold.result, nil)
        print("PASS: matched averages, missing input, plateaus, discontinuities and power source changes")
    }

    static func main() {
        checkLevelWindows()
        let upTo15 = [(5000, 3000), (9000, 3000), (12000, 3000), (15000, 3000)]
        let unreported = (0xFFFF, 0xFFFF)

        // iPhone 18 Pro on SPR AVS (PR #38).
        var s = snapshot(upTo15 + [(20000, 3000), (20000, 3000)], active: 5, volts: 18000, amps: 3000, watts: 54,
                         port: (16.9, 0.9))
        expect(labels(s), ["0 fixed 5.0 V × 3.00 A", "1 fixed 9.0 V × 3.00 A", "2 fixed 12.0 V × 3.00 A",
                           "3 fixed 15.0 V × 3.00 A", "4 fixed 20.0 V × 3.00 A", "5 sprAVS 9–20 V × 3.00 A"])
        expect(s.activeProfile?.kind, .sprAVS)
        expect(s.negotiatedContract?.label, "18.0 V × 3.00 A")
        expect(s.adapterRatedWatts, 54)
        expect(s.mayReadHalfInput(model: "iPhone19,7"), true)
        expect(s.inputWatts.map { ($0 * 100).rounded() }, 1521)
        let noContract = snapshot(upTo15 + [(20000, 3000), (20000, 3000)], active: 5,
                                  volts: 65535, amps: 65535, watts: 60)
        expect(noContract.negotiatedContract, nil)
        expect(noContract.mayReadHalfInput(model: "iPhone19,7"), true)
        // The drop is measured from the voltage in force, not from the top of the range,
        // and 6 % down at a third of the current is not called a collapse.
        expect(s.inputVoltageDropVolts.map { ($0 * 100).rounded() }, 110)
        expect(s.isInputSagging, false)
        // The same reading on a fixed 18 V contract would be.
        s = snapshot(upTo15, active: nil, volts: 18000, amps: 3000, watts: 54, port: (16.9, 0.9))
        expect(s.isInputSagging, true)

        // iPhone 18 Pro Max, 45 W charger (#16): two entries without a voltage.
        s = snapshot(upTo15 + [(20000, 3500), unreported, unreported], active: 3, volts: 15000, amps: 3000, watts: 45)
        expect(s.adapterProfiles.map(\.kind), Array(repeating: .fixed, count: 5))
        expect(s.adapterUnreportedProfileIndices, [5, 6])
        expect(s.isOnUnreportedProfile, false)
        expect(s.usesPowerDelivery, true)
        // The same menu with one of those active, which no dump has shown.
        s = snapshot(upTo15 + [(20000, 3500), unreported, unreported], active: 5, volts: 11000, amps: 3000, watts: 45,
                     port: (10.8, 1))
        expect(s.isOnUnreportedProfile, true)
        expect(s.activeProfile, nil)
        expect(s.inputVoltageDropVolts, nil)

        // iPhone 17 Pro (#12) and iPad Pro M1 (#13): nothing adjustable.
        s = snapshot(upTo15 + [(20000, 5000)], active: 3, volts: 15000, amps: 3000, watts: 45)
        expect(s.adapterProfiles.contains(where: \.isAdjustable), false)
        s = snapshot([(5000, 3000), (9000, 3000), (15000, 2000), (20000, 1500)], active: 2, volts: 15000, amps: 2000, watts: 30)
        expect(s.adapterProfiles.contains(where: \.isAdjustable), false)
        expect(s.negotiatedContract?.label, "15.0 V × 2.00 A")

        // iPhone 11 on a USB-A charger (#14): a menu, and still not PD.
        s = snapshot([(5000, 500)], active: 0, volts: 5000, amps: 1500, watts: 8, description: "usb charger")
        expect(s.usesPowerDelivery, false)
        expect(s.negotiatedContract?.label, "5.0 V × 1.50 A")

        // A 30 W charger, whose AVS stops at 15 V.
        s = snapshot([(5000, 3000), (9000, 3000), (15000, 2000), (15000, 2000)], active: 3, volts: 12000, amps: 2000, watts: 24)
        expect(s.activeProfile?.label, "9–15 V × 2.00 A")

        // Above 20 V, from the standard alone: fixed again after an adjustable entry.
        s = snapshot([(5000, 3000), (9000, 3000), (15000, 3000), (20000, 5000), unreported, (20000, 5000),
                      (28000, 5000), (28000, 5000)], active: 6, volts: 28000, amps: 5000, watts: 140)
        expect(s.adapterProfiles.map(\.kind), [.fixed, .fixed, .fixed, .fixed, .sprAVS, .fixed, .eprAVS])
        expect(s.activeProfile?.kind, .fixed)

        // The index a tick ahead of the voltage does not make a fixed profile adjustable.
        s = snapshot(upTo15 + [(20000, 3000)], active: 4, volts: 15000, amps: 3000, watts: 60)
        expect(s.activeProfile?.kind, .fixed)

        // A missing rating should never create an apparent utilisation percentage.
        let limits = PowerSnapshot(adapterDetails: ["Voltage": 65535, "AdapterVoltage": 9000, "Current": 3000, "Watts": 65535])
        expect(limits.adapterCeilingWatts, 27)
        expect(limits.reportedAdapterWatts, nil)
        let unrated = snapshot(upTo15, active: 3, volts: 15000, amps: 3000, watts: 0, port: (14.9, 1))
        expect(unrated.adapterCeilingWatts, 45)
        expect(unrated.adapterUtilisation, nil)
        let rated = snapshot(upTo15, active: 3, volts: 15000, amps: 3000, watts: 60, port: (15, 1))
        expect(rated.adapterCeilingWatts, 45)
        expect(rated.reportedAdapterWatts, 60)
        expect(rated.adapterUtilisation, 0.25)
        let shifting = snapshot(upTo15, active: 1, volts: 15000, amps: 3000, watts: 45, port: (9, 1))
        expect(shifting.isInputSagging, false)
        let us = Locale(identifier: "en_US")
        expect(ChargerComparison.parse(" 45.5 ", locale: us), 45.5)
        expect(ChargerComparison.parse("45,5", locale: Locale(identifier: "de_DE")), 45.5)
        expect(ChargerComparison.parse("0", locale: us), 0)
        for invalid in ["1,250", "-1", "45 W", "NaN", "4.5.6", ""] {
            expect(ChargerComparison.parse(invalid, locale: us), nil)
        }
        let phone = snapshot(upTo15, active: 3, volts: 15000, amps: 3000, watts: 45, port: (14, 1.5))
        let capture = ChargerComparison(phone, model: "iPhone19,7")
        expect(capture.caution, true)
        expect(capture.input, 21)
        expect(capture.difference(meter: 45), 24)
        expect(capture.difference(meter: nil), nil)
        expect(ChargerComparison(limits, model: "unknown").difference(meter: 45), nil)
        let partial = PowerSnapshot(registry: ["ExternalConnected": true, "Voltage": 4000, "InstantAmperage": 5000],
            sensors: [HIDSensors.Reading(name: "Charger VQ0u", kind: .voltage, value: 10, index: 0),
                      HIDSensors.Reading(name: "Charger IQ0u", kind: .current, value: 1, index: 1)])
        let incomplete = ChargerComparison(partial, model: "unknown")
        expect(incomplete.partial, 10)
        expect(incomplete.difference(meter: 45), nil)
        print("PD profile tests passed")
    }
}
