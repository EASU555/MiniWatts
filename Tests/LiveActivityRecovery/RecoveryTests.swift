import Foundation
import ActivityKit
import UIKit

// Only the sensor input is stubbed. Tests compile the real controller unchanged.
struct PowerSnapshot {
    var date = Date.now
    var externalConnected = true
    var externalConnectionObservation: Bool? = true
    var chargingPower: (watts: Double?, isBatterySide: Bool) = (12, false)
    var batteryWatts: Double? = 10
    var percent: Int? = 50
    var cpuUsagePercent: Double? = 24
    var downloadBytesPerSecond: Double? = 1_250_000
    var uploadBytesPerSecond: Double? = 24_000
    var socTemperature: Double? = 32
    var batteryTemperature: Double? = 30
    var hottestSensor: (value: Double, name: String)? = nil
    var isWirelessInput = false
}

@main @MainActor struct RecoveryTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }
    static func tick(_ controller: ChargingLiveActivityController,
                     enabled: Bool = true,
                     minimalMetric: LiveActivityMetric = .chargingPower) {
        controller.reconcile(snapshot: PowerSnapshot(), leadingItem: .statusIcon,
                             selectedMetric: .chargingPower, minimalMetric: minimalMetric,
                             enabled: enabled, forceUpdate: true)
    }
    static func restart(_ controller: ChargingLiveActivityController) {
        controller.restart(snapshot: PowerSnapshot(), leadingItem: .statusIcon,
                           selectedMetric: .chargingPower, minimalMetric: .chargingPower)
    }
    static func sample(_ controller: ChargingLiveActivityController, seconds: Double) async {
        let until = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while ContinuousClock.now < until {
            tick(controller)
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
    static func main() async {
        check(LiveActivityLeadingItem.uploadSpeed.metric == .uploadSpeed,
              "Left upload choice lost its reading")
        check(LiveActivityLeadingItem.downloadIcon.iconMetric == .downloadSpeed,
              "Left download icon lost its symbol")
        check(LiveActivityMinimalSelection.downloadSpeed.resolvedMetric(primary: .chargingPower)
                == .downloadSpeed, "Multi-activity choice followed the wrong side")

        // Older running activities have no network fields. Installing this build
        // must decode them and wait for a fresh network sample, not discard them.
        let legacyState = MiniWattsActivityAttributes.ContentState(
            chargeWatts: 12, powerIsBatterySide: false, externalConnected: true,
            batteryPercent: 50, cpuUsagePercent: 24,
            downloadBytesPerSecond: nil, uploadBytesPerSecond: nil,
            socTemperature: 32, batteryTemperature: 30,
            hottestTemperature: nil, hottestSensorName: nil,
            sampledAt: .now, leadingItem: .statusIcon,
            selectedMetric: .chargingPower, minimalMetric: .chargingPower,
            isWireless: false
        )
        var oldPayload = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyState))
            as! [String: Any]
        oldPayload.removeValue(forKey: "downloadBytesPerSecond")
        oldPayload.removeValue(forKey: "uploadBytesPerSecond")
        let oldData = try! JSONSerialization.data(withJSONObject: oldPayload)
        let decoded = try! JSONDecoder().decode(
            MiniWattsActivityAttributes.ContentState.self, from: oldData)
        check(decoded.downloadBytesPerSecond == nil && decoded.uploadBytesPerSecond == nil,
              "Earlier Live Activity state no longer decodes")
        check(decoded.telemetry == nil, "Earlier activity acquired invented telemetry")

        // Confirming a PiP start must not replace a running activity, refresh
        // the age of the reading or resurrect an activity disabled mid-start.
        TestSystem.reset()
        let coexistence = ChargingLiveActivityController()
        tick(coexistence)
        let existing = Activity<MiniWattsActivityAttributes>.activities.first!
        let originalContent = existing.content
        coexistence.refreshAfterPiPStart()
        for _ in 0..<50 {
            if !TestSystem.updates.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        check(TestSystem.requests == 1 && TestSystem.endings.isEmpty &&
              TestSystem.updates == [existing.id], "PiP must refresh the existing activity once")
        check(existing.content.state.sampledAt == originalContent.state.sampledAt &&
              existing.content.staleDate == originalContent.staleDate,
              "PiP start extended the life of a reading")
        tick(coexistence, enabled: false)
        coexistence.refreshAfterPiPStart()
        try? await Task.sleep(for: .milliseconds(150))
        check(TestSystem.requests == 1 && TestSystem.updates.count == 1,
              "Late PiP confirmation revived a disabled activity")

        TestSystem.reset()
        let pipHandoff = ChargingLiveActivityController()
        pipHandoff.setRelevanceScore(0)
        tick(pipHandoff)
        let beforePiP = Activity<MiniWattsActivityAttributes>.activities.first!
        UIApplication.shared.applicationState = .background
        pipHandoff.setPiPPriority(true)
        tick(pipHandoff)
        check(TestSystem.requests == 1 && TestSystem.endings.isEmpty, "Background handoff attempted")
        UIApplication.shared.applicationState = .active
        tick(pipHandoff)
        pipHandoff.setPiPPriority(true)
        tick(pipHandoff)
        try? await Task.sleep(for: .milliseconds(180))
        let afterPiP = Activity<MiniWattsActivityAttributes>.activities.first!
        check(TestSystem.requests == 2 && TestSystem.endings == [beforePiP.id] &&
              afterPiP.id != beforePiP.id && afterPiP.content.relevanceScore == 1 &&
              afterPiP.attributes.startedAt == beforePiP.attributes.startedAt,
              "PiP should replace once, preserving the start time")
        pipHandoff.setPiPPriority(false)
        try? await Task.sleep(for: .milliseconds(150))
        check(afterPiP.content.relevanceScore == 0, "PiP overrode the saved score after closing")
        TestSystem.configure(pending: true)
        pipHandoff.setPiPPriority(true)
        tick(pipHandoff)
        try? await Task.sleep(for: .milliseconds(180))
        check(TestSystem.requests == 3 && !TestSystem.endings.contains(afterPiP.id) &&
              Activity<MiniWattsActivityAttributes>.activities.map(\.id) == [afterPiP.id],
              "Unconfirmed handoff removed the healthy card or leaked an extra one")
        pipHandoff.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))

        // Staleness after suspension is recoverable without disrupting PiP.
        TestSystem.reset()
        let staleRecovery = ChargingLiveActivityController()
        tick(staleRecovery)
        try? await Task.sleep(for: .milliseconds(100))
        let staleActivity = Activity<MiniWattsActivityAttributes>.activities.first!
        staleActivity.setTestState(.stale)
        staleRecovery.recoverAfterEnteringForeground(snapshot: PowerSnapshot(), leadingItem: .statusIcon,
                                                    selectedMetric: .chargingPower, minimalMetric: .chargingPower)
        try? await Task.sleep(for: .milliseconds(150))
        check(TestSystem.requests == 1 && TestSystem.endings.isEmpty && TestSystem.updates.contains(staleActivity.id),
              "Stale activity should receive an update without replacement")
        staleRecovery.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        // Presentation changes must update the existing activity, without an
        // ActivityKit/PiP restart or a summary from a different sampling tick.
        TestSystem.reset()
        let additions = ChargingLiveActivityController()
        var additionFrame = PowerSnapshot()
        var telemetry = LiveActivityTelemetry()
        telemetry.sampledAt = additionFrame.date
        telemetry.chargeGainPercent = 8
        telemetry.batteryChargingWatts = 10
        telemetry.temperatureRates = [LiveActivityMetric.batteryTemperature.rawValue: 0.6]
        additions.telemetry = telemetry
        additions.reconcile(snapshot: additionFrame, leadingItem: .batteryChargingPower,
                            selectedMetric: .chargeGainPercent, minimalMetric: .thermalPressure,
                            enabled: true, forceUpdate: true)
        try? await Task.sleep(for: .milliseconds(150))
        check(Activity<MiniWattsActivityAttributes>.activities.first?.content.state.telemetry?.chargeGainPercent == 8,
              "The actual controller dropped current charge-gain telemetry")
        additions.showsTemperatureTrend = false
        additions.reconcile(snapshot: additionFrame, leadingItem: .batteryChargingPower,
                            selectedMetric: .batteryTemperature, minimalMetric: .chargeGainPercent,
                            enabled: true, forceUpdate: true)
        try? await Task.sleep(for: .milliseconds(150))
        check(TestSystem.requests == 1, "Changing metric options restarted the activity")
        check(Activity<MiniWattsActivityAttributes>.activities.first?.content.state.telemetry?.showsTemperatureTrend == false,
              "Trend switch did not reach the existing activity immediately")
        additionFrame.date = additionFrame.date.addingTimeInterval(1)
        additions.reconcile(snapshot: additionFrame, leadingItem: .batteryChargingPower,
                            selectedMetric: .batteryTemperature, minimalMetric: .chargeGainPercent,
                            enabled: true, forceUpdate: true)
        try? await Task.sleep(for: .milliseconds(150))
        check(Activity<MiniWattsActivityAttributes>.activities.first?.content.state.telemetry == nil,
              "The controller attached a summary from a different sampling tick")
        additionFrame.date = Date.now.addingTimeInterval(-60)
        additions.reconcile(snapshot: additionFrame, leadingItem: .statusIcon,
                            selectedMetric: .batteryTemperature, minimalMetric: .batteryTemperature,
                            enabled: true, forceUpdate: true)
        try? await Task.sleep(for: .milliseconds(150))
        check(Activity<MiniWattsActivityAttributes>.activities.first?.content.staleDate == additionFrame.date.addingTimeInterval(30),
              "Changing display options made a one-minute-old sensor sample fresh")
        additions.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        print("PASS: new telemetry, immediate options, unchanged lifecycle and sample-identity guard")

        // Rapid display choices coalesce into one ActivityKit-only
        // restart, and the replacement must carry the last selected values.
        TestSystem.reset()
        let preferences = ChargingLiveActivityController()
        var preparations = 0
        var restorations = 0
        preferences.preparePresentationForRestart = { preparations += 1; return true }
        preferences.finishPresentationRestart = { restorations += 1 }
        tick(preferences)
        try? await Task.sleep(for: .milliseconds(100))
        preferences.reconcile(snapshot: PowerSnapshot(), leadingItem: .batteryTemperature,
                              selectedMetric: .sampleAge, minimalMetric: .sampleAge,
                              enabled: true, forceUpdate: true)
        preferences.restartAfterDisplayPreferenceChange()
        try? await Task.sleep(for: .milliseconds(150))
        preferences.reconcile(snapshot: PowerSnapshot(), leadingItem: .cpuUsage,
                              selectedMetric: .batteryTemperatureRate, minimalMetric: .sampleAge,
                              enabled: true, forceUpdate: true)
        preferences.restartAfterDisplayPreferenceChange()
        // The ActivityKit hand-off is asynchronous. Wait for
        // the observed end state instead of assuming a loaded CI runner will
        // finish both in a fixed two-second wall-clock interval.
        for _ in 0..<80 {
            if TestSystem.requests >= 2 { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let selected = Activity<MiniWattsActivityAttributes>.activities.first?.content.state
        check(TestSystem.requests == 2 && TestSystem.endings.count == 1,
              "Rapid preference changes were not combined into one restart")
        check(selected?.leadingItem == .cpuUsage && selected?.selectedMetric == .batteryTemperatureRate
              && selected?.minimalMetric == .sampleAge,
              "Preference restart used an outdated display selection")
        check(preparations == 0 && restorations == 0,
              "Preference restart interrupted the floating monitor")
        preferences.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))

        TestSystem.reset()
        let disabledPreference = ChargingLiveActivityController()
        tick(disabledPreference)
        disabledPreference.restartAfterDisplayPreferenceChange()
        disabledPreference.endIfNeeded()
        try? await Task.sleep(for: .seconds(1))
        check(TestSystem.requests == 1 && !disabledPreference.isRunning,
              "A queued preference restart reopened an explicitly disabled activity")
        print("PASS: display preference restart coalesces, preserves latest selection and respects disable")

        TestSystem.reset()
        let deferredPreference = ChargingLiveActivityController()
        var recordedDeferredRecovery = false
        deferredPreference.onDiagnostic = { message in
            if message.contains("Recovery deferred until foreground") { recordedDeferredRecovery = true }
        }
        tick(deferredPreference)
        try? await Task.sleep(for: .milliseconds(100))
        deferredPreference.restartAfterDisplayPreferenceChange()
        UIApplication.shared.applicationState = .background
        for _ in 0..<80 {
            if recordedDeferredRecovery { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        check(recordedDeferredRecovery, "Background preference change did not record deferred recovery")
        check(TestSystem.requests == 1 && TestSystem.endings.isEmpty,
              "A background preference restart destroyed the visible activity")
        let updatesBefore = TestSystem.updates.count
        tick(deferredPreference)
        for _ in 0..<20 {
            if TestSystem.updates.count > updatesBefore { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        check(TestSystem.updates.count > updatesBefore,
              "A deferred preference restart froze background updates")
        UIApplication.shared.applicationState = .active
        deferredPreference.recoverAfterEnteringForeground(snapshot: PowerSnapshot(), leadingItem: .statusIcon,
                                                          selectedMetric: .chargingPower, minimalMetric: .chargingPower)
        for _ in 0..<80 {
            if TestSystem.requests >= 2 { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        check(TestSystem.requests == 2, "Deferred preference restart did not resume in the foreground")
        deferredPreference.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        print("PASS: display preference restart waits for foreground")

        // Early arrivals must be delivered without waiting for a third tick.
        TestSystem.reset()
        let cadence = ChargingLiveActivityController()
        tick(cadence)
        var frame = PowerSnapshot()
        for temperature in [30.1, 30.2, 30.3] {
            frame.batteryTemperature = temperature
            cadence.reconcile(snapshot: frame, leadingItem: .statusIcon, selectedMetric: .chargingPower,
                              minimalMetric: .chargingPower, enabled: true)
        }
        check(TestSystem.updates.isEmpty, "Early samples bypassed the one-second cadence")
        let initial = Activity<MiniWattsActivityAttributes>.activities.first!
        for _ in 0..<40 {
            if initial.content.state.batteryTemperature == 30.3 { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        check(TestSystem.updates == [initial.id] && initial.content.state.batteryTemperature == 30.3,
              "The scheduled update dropped or replayed an intermediate reading")
        cadence.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))
        print("PASS: subsecond samples coalesce into one latest reading at the deadline")

        // A failed connection observation must not turn a positive charging
        // battery rail into an apparent discharge-power readout on the island.
        TestSystem.reset()
        let unavailable = ChargingLiveActivityController()
        var unknownSnapshot = PowerSnapshot()
        unknownSnapshot.externalConnected = false
        unknownSnapshot.externalConnectionObservation = nil
        unavailable.reconcile(snapshot: unknownSnapshot, leadingItem: .statusIcon,
                              selectedMetric: .chargingPower, minimalMetric: .chargingPower,
                              enabled: true, forceUpdate: true)
        try? await Task.sleep(for: .milliseconds(300))
        guard let unavailableActivity = Activity<MiniWattsActivityAttributes>.activities.first else {
            fatalError("Unknown-reading test did not create an activity")
        }
        check(unavailableActivity.content.state.chargeWatts == nil
              && unavailableActivity.content.state.externalConnected == nil,
              "Unknown external power invented a discharge reading")
        unavailable.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        print("PASS: unknown power state does not invent a Live Activity reading")

        // A pending request used to have its 8 s deadline reset by every tick.
        TestSystem.reset()
        TestSystem.configure(pending: true)
        let pending = ChargingLiveActivityController()
        tick(pending)
        await sample(pending, seconds: 9.5)
        check(TestSystem.requests >= 2, "Pending deadline was postponed by sampling")
        check(TestSystem.requests <= 3, "Recovery is creating an activity storm")
        check(pending.diagnosticSummary.contains("automaticRetries=1"),
              "The pending failure was not counted")
        Activity<MiniWattsActivityAttributes>.activities.first?.setTestState(.active)
        try? await Task.sleep(for: .milliseconds(150))
        check(pending.diagnosticSummary.contains("automaticRetries=0"),
              "A successfully active activity did not clear old failure counts")
        pending.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        print("PASS: pending deadline fires while samples continue")

        // The first end wedges, but a later ID-scoped end releases the old
        // presentation. No replacement may be created before that release.
        TestSystem.reset()
        let hung = ChargingLiveActivityController()
        tick(hung)
        try? await Task.sleep(for: .milliseconds(100))
        let oldID = Activity<MiniWattsActivityAttributes>.activities.first!.id
        TestSystem.configure(endDelays: [.seconds(12)])
        restart(hung)
        await sample(hung, seconds: 2)
        check(TestSystem.requests == 1, "Replacement was created before the old activity ended")
        await sample(hung, seconds: 4)
        check(TestSystem.requests == 2, "ID-scoped end retry did not unblock replacement")
        check(hung.recoveryStatus == .running, "Restart button remained stuck")
        check(!TestSystem.updates.contains(oldID), "Sampling re-adopted the retiring activity")
        check(TestSystem.endings.filter { $0 == oldID }.count == 2,
              "Expected one bounded retry of the stuck end")
        // The old end finishes late, after a replacement is already running.
        await sample(hung, seconds: 7)
        check(hung.isRunning, "Late cleanup removed the new activity")
        check(TestSystem.requests == 2, "Late cleanup forced another replacement")
        TestSystem.configure()
        hung.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        print("PASS: end retry waits for release, ticks cannot resurrect old activity, late cleanup is scoped")

        // A deadline must report failure, not create a second active activity.
        // Even the ordinary one-second reconcile path must honor that block.
        TestSystem.reset()
        let blocked = ChargingLiveActivityController()
        tick(blocked)
        TestSystem.configure(endDelay: .seconds(20))
        restart(blocked)
        await sample(blocked, seconds: 13)
        check(TestSystem.requests == 1, "End deadline created competing active activities")
        if case .failed = blocked.recoveryStatus {} else {
            fatalError("Unreleased activity was incorrectly reported as a successful restart")
        }
        TestSystem.configure()
        await sample(blocked, seconds: 6)
        check(TestSystem.requests == 2 && blocked.isRunning,
              "Releasing the old activity did not unblock recovery")
        blocked.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        print("PASS: release deadline blocks replacement and subsequent ticks until cleanup succeeds")

        // The island can be missing while ActivityKit still accepts updates.
        // A user report must force replacement even when that activity is active.
        TestSystem.reset()
        let missingIsland = ChargingLiveActivityController()
        tick(missingIsland)
        let hiddenID = Activity<MiniWattsActivityAttributes>.activities.first!.id
        missingIsland.preparePresentationForRestart = {
            fatalError("Restoring the island interrupted the floating monitor")
        }
        missingIsland.finishPresentationRestart = {
            fatalError("Restoring the island attempted to resume an untouched monitor")
        }
        var missingEvidence = ""
        missingIsland.onDiagnostic = { message in
            if message.contains("User reported missing Dynamic Island") { missingEvidence = message }
        }
        missingIsland.restoreDynamicIsland(snapshot: PowerSnapshot(),
                                           leadingItem: .statusIcon,
                                           selectedMetric: .batteryTemperature,
                                           minimalMetric: .batteryTemperature)
        for _ in 0..<30 {
            if TestSystem.requests == 2 { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let replacement = Activity<MiniWattsActivityAttributes>.activities.first
        check(replacement?.id != hiddenID && replacement?.content.state.selectedMetric == .batteryTemperature
              && TestSystem.endings == [hiddenID], "The missing island did not receive a fresh activity")
        check(missingEvidence.contains(hiddenID) && missingEvidence.contains("state=active"),
              "The report lost the activity state from before recovery")
        missingIsland.finishPresentationRestart = nil
        missingIsland.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        print("PASS: a missing island can replace an active activity without interrupting PiP")

        TestSystem.reset()
        let wentToBackground = ChargingLiveActivityController()
        tick(wentToBackground)
        var finishedPreparation = false
        wentToBackground.preparePresentationForRestart = {
            UIApplication.shared.applicationState = .background
            return true
        }
        wentToBackground.finishPresentationRestart = { finishedPreparation = true }
        restart(wentToBackground)
        for _ in 0..<30 {
            if finishedPreparation { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        check(finishedPreparation && wentToBackground.isRunning && TestSystem.endings.isEmpty,
              "Leaving the foreground during PiP preparation destroyed the existing activity")
        UIApplication.shared.applicationState = .active
        wentToBackground.preparePresentationForRestart = { true }
        wentToBackground.recoverAfterEnteringForeground(snapshot: PowerSnapshot(), leadingItem: .statusIcon,
                                                        selectedMetric: .chargingPower, minimalMetric: .chargingPower)
        for _ in 0..<30 {
            if TestSystem.requests == 2 { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        check(TestSystem.requests == 2, "Deferred restart did not continue in the foreground")
        wentToBackground.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        print("PASS: leaving during PiP preparation preserves the old activity until foreground return")

        // PiP preparation happens before old activities are ended, and only the
        // latest restart may resume the user's window after replacement succeeds.
        TestSystem.reset()
        let coordinated = ChargingLiveActivityController()
        tick(coordinated)
        var prepared = 0
        var restored = 0
        coordinated.preparePresentationForRestart = {
            check(TestSystem.endings.isEmpty, "Activity teardown preceded PiP preparation")
            prepared += 1
            try? await Task.sleep(for: .milliseconds(400))
            return !Task.isCancelled
        }
        coordinated.finishPresentationRestart = {
            check(TestSystem.requests == 2, "PiP resumed before replacement was requested")
            check(Activity<MiniWattsActivityAttributes>.activities.count == 1,
                  "PiP resumed while old and new activities were both registered")
            restored += 1
        }
        restart(coordinated)
        try? await Task.sleep(for: .milliseconds(100))
        restart(coordinated)
        await sample(coordinated, seconds: 2)
        check(prepared == 2 && restored == 1,
              "Superseded restart lost or duplicated PiP resume intent")
        coordinated.finishPresentationRestart = nil
        coordinated.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        print("PASS: only latest explicit recovery restores PiP after a single replacement")

        TestSystem.reset()
        let preparationFailed = ChargingLiveActivityController()
        tick(preparationFailed)
        preparationFailed.preparePresentationForRestart = { false }
        restart(preparationFailed)
        await sample(preparationFailed, seconds: 1)
        check(TestSystem.requests == 1 && TestSystem.endings.isEmpty
              && preparationFailed.isRunning,
              "Failed PiP release destroyed the existing activity")
        preparationFailed.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        print("PASS: failed PiP release preserves the existing activity")

        // If there was no existing activity, repeated sensor ticks used to
        // retry a failed AVKit release immediately and disturb PiP indefinitely.
        TestSystem.reset()
        let failedWithoutActivity = ChargingLiveActivityController()
        var releaseAttempts = 0
        failedWithoutActivity.preparePresentationForRestart = {
            releaseAttempts += 1
            return false
        }
        restart(failedWithoutActivity)
        await sample(failedWithoutActivity, seconds: 1.2)
        check(releaseAttempts == 1 && TestSystem.requests == 0,
              "A failed PiP release was retried on every sensor tick")
        failedWithoutActivity.preparePresentationForRestart = { true }
        restart(failedWithoutActivity)
        await sample(failedWithoutActivity, seconds: 1.5)
        check(TestSystem.requests == 1 && failedWithoutActivity.isRunning,
              "A fresh explicit restart did not clear the failed-release block")
        failedWithoutActivity.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        print("PASS: failed PiP release is bounded and an explicit retry can recover")

        // A second tap during a slow end/replacement must supersede the old
        // lifecycle attempt. The old behavior silently ignored every tap until
        // its task returned, making force-quitting look like the only recovery.
        TestSystem.reset()
        let repeated = ChargingLiveActivityController()
        var restartEvents: [String] = []
        repeated.onDiagnostic = { restartEvents.append($0) }
        tick(repeated)
        try? await Task.sleep(for: .milliseconds(100))
        TestSystem.configure(endDelay: .seconds(4))
        restart(repeated)
        try? await Task.sleep(for: .seconds(1))
        restart(repeated)
        check(restartEvents.contains("Superseding unfinished restart"),
              "Second restart was ignored while the first was still pending")
        await sample(repeated, seconds: 5)
        check(TestSystem.requests == 2 && repeated.recoveryStatus == .running,
              "Repeated restart did not recover in the same process")
        TestSystem.configure()
        repeated.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        print("PASS: repeated manual restart supersedes a pending lifecycle task")

        // Background update timeout must never end the only visible activity.
        TestSystem.reset()
        let background = ChargingLiveActivityController()
        tick(background)
        try? await Task.sleep(for: .milliseconds(100))
        TestSystem.configure(updateDelay: .seconds(12))
        UIApplication.shared.applicationState = .background
        await sample(background, seconds: 9)
        check(TestSystem.endings.isEmpty, "Background timeout destroyed the current activity")
        check(TestSystem.requests == 1, "Background timeout tried to create an activity")
        UIApplication.shared.applicationState = .active
        TestSystem.configure()
        background.recoverAfterEnteringForeground(snapshot: PowerSnapshot(),
                                                   leadingItem: .statusIcon,
                                                   selectedMetric: .chargingPower,
                                                   minimalMetric: .chargingPower)
        await sample(background, seconds: 1)
        check(TestSystem.requests == 2, "Foreground recovery did not replace failed pipeline")
        background.endIfNeeded()
        await sample(background, seconds: 0) // keep the explicit stop as the last action
        try? await Task.sleep(for: .milliseconds(300))
        check(!background.isRunning, "Explicit stop left an activity in the controller")
        print("PASS: background timeout preserves activity and foreground repairs it")

        TestSystem.reset()
        let delayed = ChargingLiveActivityController()
        tick(delayed)
        try? await Task.sleep(for: .milliseconds(100))
        TestSystem.configure(updateDelay: .seconds(10))
        UIApplication.shared.applicationState = .background
        await sample(delayed, seconds: 9)
        TestSystem.configure()
        var latest = PowerSnapshot()
        latest.batteryTemperature = 37.8
        delayed.reconcile(snapshot: latest, leadingItem: .statusIcon, selectedMetric: .chargingPower,
                          minimalMetric: .chargingPower, enabled: true)
        let resumed = Activity<MiniWattsActivityAttributes>.activities.first!
        for _ in 0..<40 {
            if resumed.content.state.sampledAt == latest.date { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        check(resumed.content.state.batteryTemperature == 37.8 && resumed.content.state.sampledAt == latest.date,
              "Late completion replayed the sample queued before timeout instead of the newest one")
        check(TestSystem.requests == 1 && TestSystem.endings.isEmpty,
              "A slow background update unnecessarily replaced the activity")
        check(TestSystem.updates.count > 1, "Late successful update did not resume sampling")
        UIApplication.shared.applicationState = .active
        delayed.endIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        print("PASS: late successful background update resumes without reopening app")

        TestSystem.reset()
        let toggled = ChargingLiveActivityController()
        tick(toggled)
        TestSystem.configure(endDelay: .seconds(2))
        toggled.endIfNeeded()
        for _ in 0..<5 { tick(toggled, enabled: false) }
        restart(toggled)
        await sample(toggled, seconds: 3)
        check(TestSystem.requests == 2, "Off/on sequence failed to create a replacement")
        check(toggled.isRunning, "Old stop operation removed the replacement")
        TestSystem.configure()
        toggled.endIfNeeded()
        print("PASS: rapid off/on and repeated disabled ticks")

        // Changing the minimal readout must update the existing activity, not
        // create a second activity that competes for an iPhone 18 Pro's slots.
        TestSystem.reset()
        check(LiveActivityMinimalSelection.followRightSide.resolvedMetric(primary: .socTemperature)
              == .socTemperature, "Follow-right selection did not resolve")
        let minimal = ChargingLiveActivityController()
        tick(minimal)
        try? await Task.sleep(for: .milliseconds(100))
        guard let active = Activity<MiniWattsActivityAttributes>.activities.first else {
            fatalError("Minimal metric test did not start an activity")
        }
        tick(minimal, minimalMetric: .batteryTemperature)
        try? await Task.sleep(for: .milliseconds(150))
        check(active.content.state.minimalMetric == .batteryTemperature,
              "Minimal metric change did not reach ActivityKit")
        check(TestSystem.requests == 1, "Minimal metric change created another activity")
        minimal.endIfNeeded()
        print("PASS: minimal readout selection updates the existing activity")

        // Changing the relevance hint must update the same ActivityContent in
        // place. Placement is iOS-owned, so only the submitted hint is testable.
        TestSystem.reset()
        let priority = ChargingLiveActivityController()
        tick(priority)
        try? await Task.sleep(for: .milliseconds(100))
        guard let priorityActivity = Activity<MiniWattsActivityAttributes>.activities.first else {
            fatalError("Priority test did not start an activity")
        }
        check(priorityActivity.content.relevanceScore == 1, "Default relevance changed")
        priority.setRelevanceScore(0)
        tick(priority)
        try? await Task.sleep(for: .milliseconds(150))
        check(priorityActivity.content.relevanceScore == 0, "Lower relevance did not reach ActivityKit")
        check(TestSystem.requests == 1, "Changing relevance restarted the activity")
        priority.setRelevanceScore(1)
        tick(priority)
        try? await Task.sleep(for: .milliseconds(150))
        check(priorityActivity.content.relevanceScore == 1, "Higher relevance did not reach ActivityKit")
        priority.endIfNeeded()
        print("PASS: relevance switches between 0 and 1 on the existing activity")

        // The report needs real enqueue/start/return times, not the one-second
        // request interval mislabeled as an observed Dynamic Island frame rate.
        TestSystem.reset()
        let timed = ChargingLiveActivityController()
        var traces: [LiveActivityUpdateTrace] = []
        timed.onUpdateTrace = { traces.append($0) }
        tick(timed)
        try? await Task.sleep(for: .milliseconds(100))
        tick(timed)
        try? await Task.sleep(for: .milliseconds(150))
        check(traces.count == 1, "Expected one completed update trace")
        check(traces[0].returned && traces[0].sampledAt != nil,
              "Update trace omitted the sample or ActivityKit return")
        check(traces[0].enqueuedAt <= traces[0].startedAt
              && traces[0].startedAt <= traces[0].finishedAt,
              "Update trace stages are not chronological")
        timed.endIfNeeded()
        print("PASS: ActivityKit update timing reports sample, enqueue, start and return")
    }
}
