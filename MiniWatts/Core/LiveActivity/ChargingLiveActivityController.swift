import ActivityKit
import Foundation
import UIKit

enum LiveActivityRecoveryStatus: Equatable {
    case idle
    case restarting
    case running
    case failed(String)
}

/// A returned ActivityKit update is not proof that iOS rendered a new island
/// frame. Keep the three app-observable stages separate in problem reports.
nonisolated struct LiveActivityUpdateTrace: Sendable {
    let activityID: String
    let sampledAt: Date?
    let enqueuedAt: Date
    let startedAt: Date
    let finishedAt: Date
    let returned: Bool
}

/// Owns the charging Live Activity without leaking ActivityKit into the sensor model.
/// Sensor sampling is owned by the app/PiP, not by the activity. Updates are
/// coalesced through one task: ActivityKit can take
/// longer than a sensor tick to accept an update, and launching a detached task per
/// second eventually leaves a queue of old values competing with the newest one.
@MainActor
final class ChargingLiveActivityController {
    private static let updateInterval: Duration = .seconds(1)
    /// `staleDate` is a presentation deadline, not an update timer. Four seconds was
    /// too close to the one-second sampling cadence and turned ordinary ActivityKit
    /// scheduling jitter into a false "paused" state. Updates remain once per second;
    /// this only gives the system enough grace before declaring the reading stale.
    private static let staleInterval: TimeInterval = 30
    /// A request that remains pending this long has normally lost its presentation
    /// hand-off. Likewise, an update that never returns must not hold the coalescing
    /// queue forever while the UI continues to claim that fresh values were sent.
    private static let operationTimeout: Duration = .seconds(8)
    private static let operationTimeoutSeconds: TimeInterval = 8
    private static let requestRetryInterval: TimeInterval = 5
    private static let systemReleaseTimeout: Duration = .seconds(12)
    /// An ActivityKit end call can fail to return even after its own UI is gone.
    /// Permit a later explicit retry instead of keeping its ID locked forever.
    private static let endOperationLease: Duration = .seconds(4)
    private static let replacementAttemptCount = 4
    /// ActivityKit can take a moment to publish a newly requested activity through
    /// `Activity.activities`. Do not mistake that short hand-off for a vanished
    /// activity and create a duplicate.
    private static let requestGraceInterval: TimeInterval = 3

    private var activity: Activity<MiniWattsActivityAttributes>?
    private var lastRequestAt = Date.distantPast
    private var nextUpdateAt = ContinuousClock.now
    private var scheduledUpdate: Task<Void, Never>?
    private var lastLeadingItem: LiveActivityLeadingItem?
    private var lastMetric: LiveActivityMetric?
    private var latestState: MiniWattsActivityAttributes.ContentState?
    private var pendingUpdate: ActivityContent<MiniWattsActivityAttributes.ContentState>?
    private var pendingUpdateEnqueuedAt: Date?
    private var updateInFlight = false
    private var updateGeneration = 0
    private var inFlightActivityID: String?
    private var updateTimeoutTask: Task<Void, Never>?
    private var activityStateTask: Task<Void, Never>?
    private var pendingStateTimeoutTask: Task<Void, Never>?
    private var pendingStateActivityID: String?
    private var enabled = false
    private var relevanceScore: Double = 1
    private var pipPriority = false
    private var prePiPActivityID: String?
    private var effectiveScore: Double { pipPriority ? 1 : relevanceScore }
    var telemetry: LiveActivityTelemetry?
    var showsTemperatureTrend = true
    private var needsForegroundRecovery = false
    /// A deferred preference change can keep feeding the existing healthy activity.
    private var restartOnForeground = false
    private var automaticRecoveryCount = 0
    private var retiredActivityIDs: Set<String> = []
    private var blockedActivityIDs: Set<String> = []
    private var pendingPresentationRepair = false
    /// If AVKit refused to release PiP, do not tear it down again every tick.
    /// A fresh explicit restart may try once more.
    private var presentationRepairFailed = false
    /// End calls may never return. Retry an ID only after its lease expires and
    /// never await the worker. A late worker can only end its captured old ID.
    private var endingActivityTokens: [String: UUID] = [:]
    private var endRetryNotBefore: [String: Date] = [:]
    var onDiagnostic: ((String) -> Void)?
    var onUpdateTrace: ((LiveActivityUpdateTrace) -> Void)?
    var onDetailChange: ((String) -> Void)?
    /// Explicit recovery releases AVKit's presentation before replacing an
    /// ActivityKit presentation, then restores the user's PiP session.
    var preparePresentationForRestart: (@MainActor () async -> Bool)?
    var finishPresentationRestart: (@MainActor () -> Void)?
    private(set) var recoveryDetail = "" {
        didSet { onDetailChange?(recoveryDetail) }
    }

    private func record(_ message: String) {
        recoveryDetail = message
        onDiagnostic?(message)
    }
    /// Serializes an explicit stop/restart so an asynchronous end from the old
    /// activity can never race with, or accidentally occupy the slot needed by,
    /// the replacement.
    private var lifecycleTask: Task<Void, Never>?
    private var lifecycleGeneration = 0
    private var preferenceRestartTask: Task<Void, Never>?
    private(set) var recoveryStatus = LiveActivityRecoveryStatus.idle {
        didSet {
            guard recoveryStatus != oldValue else { return }
            onRecoveryStatusChange?(recoveryStatus)
        }
    }

    var onRecoveryStatusChange: ((LiveActivityRecoveryStatus) -> Void)? {
        didSet { onRecoveryStatusChange?(recoveryStatus) }
    }

    init() { synchronizeActivityWithSystem() }

    static var areActivitiesEnabled: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    var isRunning: Bool { activity != nil }

    var diagnosticSummary: String {
        let system = Activity<MiniWattsActivityAttributes>.activities
            .map { "\($0.id):\($0.activityState)" }.sorted().joined(separator: ",")
        return "cached=\(activity?.id ?? "none") system=[\(system)] "
            + "blocked=\(ongoingActivityIDs(in: blockedActivityIDs).count) "
            + "pipReleaseFailed=\(presentationRepairFailed) "
            + "automaticRetries=\(automaticRecoveryCount) "
            + "restartOnForeground=\(restartOnForeground) stalledUpdate=\(needsForegroundRecovery) "
            + "restarting=\(lifecycleTask != nil) relevance=\(effectiveScore) saved=\(relevanceScore) pipPriority=\(pipPriority) "
            + "appState=\(UIApplication.shared.applicationState)"
    }

    var contentDiagnosticSummary: String {
        guard let activity else { return "No current ActivityKit content" }
        let content = activity.content
        let state = content.state
        let age = state.sampledAt.map { String(format: "%.2fs", Date.now.timeIntervalSince($0)) } ?? "unknown"
        let staleIn = content.staleDate.map { String(format: "%.2fs", $0.timeIntervalSinceNow) } ?? "none"
        return "id=\(activity.id) state=\(activity.activityState) contentAge=\(age) staleIn=\(staleIn) "
            + "left=\(state.leadingItem?.rawValue ?? "default") right=\(state.selectedMetric.rawValue) "
            + "multiple=\(state.minimalMetric?.rawValue ?? "default") updateInFlight=\(updateInFlight)"
    }

    func setRelevanceScore(_ score: Int) {
        relevanceScore = score == 0 ? 0 : 1
    }

    func reconcile(snapshot: PowerSnapshot,
                   leadingItem: LiveActivityLeadingItem,
                   selectedMetric: LiveActivityMetric,
                   minimalMetric: LiveActivityMetric,
                   enabled: Bool,
                   forceUpdate: Bool = false) {
        guard enabled else {
            endIfNeeded()
            return
        }
        self.enabled = true

        let state = contentState(from: snapshot,
                                      leadingItem: leadingItem,
                                      selectedMetric: selectedMetric,
                                      minimalMetric: minimalMetric)
        latestState = state
        // Sampling continues during recovery, but must not re-adopt or update the
        // activity being ended. Keep only the newest reading for the replacement.
        guard lifecycleTask == nil else { return }
        if needsForegroundRecovery || (restartOnForeground && UIApplication.shared.applicationState == .active) {
            guard UIApplication.shared.applicationState == .active else { return }
            recoverAfterEnteringForeground(snapshot: snapshot,
                                           leadingItem: leadingItem,
                                           selectedMetric: selectedMetric,
                                           minimalMetric: minimalMetric)
            return
        }

        // `activityState` on a retained Activity object can lag behind the system
        // removing it. The static list is ActivityKit's source of truth for the
        // app's current activities, so reconcile the cached reference every tick.
        // This is what lets an enabled activity recover without killing the app.
        synchronizeActivityWithSystem()

        let now = Date.now

        if activity == nil {
            let blocked = ongoingActivityIDs(in: blockedActivityIDs)
            if !blocked.isEmpty {
                scheduleEnds(for: blocked)
                return
            }
            blockedActivityIDs.removeAll()
            guard !presentationRepairFailed else { return }
            if pendingPresentationRepair, UIApplication.shared.applicationState == .active {
                guard Self.areActivitiesEnabled,
                      now.timeIntervalSince(lastRequestAt) >= Self.requestRetryInterval else { return }
                beginRestart(state: state,
                             leadingItem: leadingItem,
                             selectedMetric: selectedMetric,
                             at: now,
                             repairsPresentation: true)
                return
            }
            guard lifecycleTask == nil else { return }
            guard Self.areActivitiesEnabled else { return }
            guard UIApplication.shared.applicationState == .active else { return }
            guard now.timeIntervalSince(lastRequestAt) >= Self.requestRetryInterval else { return }
            requestActivity(state: state,
                            leadingItem: leadingItem,
                            selectedMetric: selectedMetric,
                            at: now)
            return
        }

        if handOffAfterPiPIfNeeded(state: state, now: now) { return }
        let immediate = forceUpdate || leadingItem != lastLeadingItem || selectedMetric != lastMetric
        lastLeadingItem = leadingItem
        lastMetric = selectedMetric
        pendingUpdate = content(for: state, at: now)
        pendingUpdateEnqueuedAt = now
        // A 0.99 s sample used to miss the one-second gate and disappear.
        // Keep one newest reading and deliver it at the existing deadline.
        if immediate || ContinuousClock.now >= nextUpdateAt {
            scheduledUpdate?.cancel()
            scheduledUpdate = nil
            beginUpdatingIfNeeded()
        } else if scheduledUpdate == nil {
            let deadline = nextUpdateAt
            scheduledUpdate = Task { @MainActor [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                self.scheduledUpdate = nil
                self.beginUpdatingIfNeeded()
            }
        }
    }

    /// Scope the change to a confirmed PiP session. If the user has already
    /// switched apps, only a subsequent foreground sample may request a card.
    func setPiPPriority(_ active: Bool) {
        guard pipPriority != active else { return }
        pipPriority = active
        prePiPActivityID = active && enabled ? activity?.id : nil
        record("PiP priority changed; \(diagnosticSummary)")
        if active, lifecycleTask == nil, !needsForegroundRecovery, !restartOnForeground,
           let state = latestState {
            _ = handOffAfterPiPIfNeeded(state: state, now: .now)
        } else if !active {
            refreshAfterPiPStart()
        }
    }

    private func handOffAfterPiPIfNeeded(
        state: MiniWattsActivityAttributes.ContentState, now: Date
    ) -> Bool {
        guard let oldID = prePiPActivityID, UIApplication.shared.applicationState == .active else { return false }
        prePiPActivityID = nil
        guard let current = activity, current.id == oldID,
              current.activityState == .active || current.activityState == .stale,
              preferenceRestartTask == nil, !pendingPresentationRepair,
              Self.areActivitiesEnabled, let sampledAt = state.sampledAt,
              now.timeIntervalSince(sampledAt) < Self.staleInterval else { return false }
        do {
            let candidate = try Activity.request(
                attributes: MiniWattsActivityAttributes(startedAt: current.attributes.startedAt),
                content: content(for: state, at: now), pushType: nil)
            guard candidate.id != oldID else { return false }
            guard candidate.activityState == .active else {
                retiredActivityIDs.insert(candidate.id)
                scheduleEnds(for: [candidate.id])
                record("PiP handoff unconfirmed; retained \(oldID)")
                return false
            }
            resetLocalActivity()
            adopt(candidate)
            lastRequestAt = now
            nextUpdateAt = ContinuousClock.now.advanced(by: Self.updateInterval)
            lastLeadingItem = state.leadingItem
            lastMetric = state.selectedMetric
            retiredActivityIDs.insert(oldID)
            scheduleEnds(for: [oldID])
            reportRequested(candidate)
            record("PiP handoff accepted \(oldID) -> \(candidate.id); \(contentDiagnosticSummary)")
            return true
        } catch {
            record("PiP handoff rejected; retained \(oldID) code=\((error as NSError).code)")
            return false
        }
    }

    /// Re-submit the current reading once after AVKit presents its window.
    /// This is never a request to end, create or restart either presentation.
    func refreshAfterPiPStart() {
        record("PiP settled; \(diagnosticSummary) \(contentDiagnosticSummary)")
        guard enabled, lifecycleTask == nil, !needsForegroundRecovery,
              !restartOnForeground, !updateInFlight, let activity,
              activity.activityState == .active || activity.activityState == .stale,
              let state = latestState, let sampledAt = state.sampledAt else { return }
        let now = Date.now
        guard now.timeIntervalSince(sampledAt) < Self.staleInterval else { return }
        scheduledUpdate?.cancel()
        scheduledUpdate = nil
        pendingUpdate = content(for: state, at: now)
        pendingUpdateEnqueuedAt = now
        beginUpdatingIfNeeded()
    }

    /// Ends every activity from this app, waits for ActivityKit to release the
    /// system presentation, then requests a completely new one. Use this for an
    /// explicit user restart: a cached activity can remain `.active` even when its
    /// Dynamic Island presentation has disappeared, which cannot be diagnosed from
    /// `activityState` alone.
    func restart(snapshot: PowerSnapshot,
                 leadingItem: LiveActivityLeadingItem,
                 selectedMetric: LiveActivityMetric,
                 minimalMetric: LiveActivityMetric,
                 repairsPresentation: Bool = true) {
        preferenceRestartTask?.cancel()
        preferenceRestartTask = nil
        enabled = true
        let state = contentState(from: snapshot,
                                      leadingItem: leadingItem,
                                      selectedMetric: selectedMetric,
                                      minimalMetric: minimalMetric)
        restart(using: state, repairsPresentation: repairsPresentation)
    }

    /// The user can see that the island disappeared even when ActivityKit
    /// still lists the activity as active. Replace that activity while leaving
    /// AVKit running so background sensor sampling can continue.
    func restoreDynamicIsland(snapshot: PowerSnapshot,
                              leadingItem: LiveActivityLeadingItem,
                              selectedMetric: LiveActivityMetric,
                              minimalMetric: LiveActivityMetric) {
        record("User reported missing Dynamic Island; \(contentDiagnosticSummary)")
        restart(snapshot: snapshot, leadingItem: leadingItem, selectedMetric: selectedMetric,
                minimalMetric: minimalMetric, repairsPresentation: false)
    }

    /// Coalesce rapid picker changes into one presentation restart. Keep the
    /// latest state, rather than the snapshot from the first selection. The user
    /// explicitly wants changes to take effect without a separate restart tap.
    func restartAfterDisplayPreferenceChange() {
        guard enabled else { return }
        preferenceRestartTask?.cancel()
        preferenceRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self, self.enabled,
                  let state = self.latestState else { return }
            self.preferenceRestartTask = nil
            guard UIApplication.shared.applicationState == .active else {
                self.restartOnForeground = true
                self.record("Recovery deferred until foreground; keeping current activity updates enabled")
                return
            }
            self.record("Display preferences changed; restarting Live Activity only")
            self.restart(using: state, repairsPresentation: false)
        }
    }

    private func restart(using state: MiniWattsActivityAttributes.ContentState,
                         repairsPresentation: Bool) {
        automaticRecoveryCount = 0
        presentationRepairFailed = false
        if repairsPresentation { pendingPresentationRepair = true }
        latestState = state
        // A previous restart may be waiting for ActivityKit to release an old
        // presentation. A second user request must replace that attempt, rather
        // than silently returning until the app process is relaunched.
        if lifecycleTask != nil {
            lifecycleGeneration &+= 1
            lifecycleTask?.cancel()
            lifecycleTask = nil
            record("Superseding unfinished restart")
        }
        beginRestart(state: state,
                     leadingItem: state.leadingItem ?? .statusIcon,
                     selectedMetric: state.selectedMetric,
                     at: state.sampledAt ?? .now,
                     repairsPresentation: repairsPresentation)
    }

    private func beginRestart(
        state: MiniWattsActivityAttributes.ContentState,
        leadingItem: LiveActivityLeadingItem,
        selectedMetric: LiveActivityMetric,
        at date: Date,
        repairsPresentation: Bool = false
    ) {
        guard enabled else { return }
        guard Self.areActivitiesEnabled else {
            recoveryStatus = .failed("Live Activities are disabled by the system.")
            return
        }
        guard UIApplication.shared.applicationState == .active else {
            // An update timeout is not permission to destroy the current activity
            // off-screen: Activity.request cannot replace it there.
            needsForegroundRecovery = true
            record("Recovery deferred until foreground; current activity retained")
            return
        }
        guard lifecycleTask == nil else { return }
        let repairsPresentation = repairsPresentation || pendingPresentationRepair
        needsForegroundRecovery = false
        restartOnForeground = false
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        lifecycleTask?.cancel()
        lifecycleTask = nil
        recoveryStatus = .restarting
        record("Restart requested; \(diagnosticSummary)")

        lifecycleTask = Task { @MainActor [weak self] in
            guard let self,
                  self.lifecycleGeneration == generation else { return }
            defer {
                if self.lifecycleGeneration == generation {
                    self.lifecycleTask = nil
                    if repairsPresentation { self.finishPresentationRestart?() }
                }
            }
            if repairsPresentation, let prepare = self.preparePresentationForRestart {
                self.record("Releasing PiP presentation before ActivityKit restart")
                let prepared = await prepare()
                guard !Task.isCancelled, self.lifecycleGeneration == generation else { return }
                guard prepared else {
                    self.pendingPresentationRepair = false
                    self.presentationRepairFailed = true
                    self.recoveryStatus = .failed("Picture in Picture did not release its system presentation.")
                    self.record("PiP release failed; existing activity retained")
                    return
                }
            }

            // PiP preparation can suspend this task while the user locks the
            // phone or leaves the app. Keep the old activity if its replacement
            // cannot currently be requested.
            guard UIApplication.shared.applicationState == .active else {
                self.restartOnForeground = true
                self.recoveryStatus = self.activity == nil ? .idle : .running
                self.record("Recovery deferred until foreground after PiP preparation; current activity retained")
                return
            }

            // Only IDs cross into ActivityKit's concurrent end operation. The
            // framework objects aren't Sendable under Swift 6 strict isolation.
            let activityIDs = self.allKnownActivityIDs()
            self.retiredActivityIDs.formUnion(activityIDs)
            self.blockedActivityIDs.formUnion(activityIDs)
            self.resetLocalActivity()
            self.record("Ending old activities: \(activityIDs.count)")
            self.scheduleEnds(for: activityIDs)

            // `end` returning does not mean the old presentation has released its
            // ActivityKit slot. Wait for the framework's source-of-truth list to
            // confirm release instead of relying on a fixed 400 ms delay.
            let released = await self.waitForSystemRelease(of: activityIDs, generation: generation)
            guard !Task.isCancelled,
                  self.lifecycleGeneration == generation else { return }
            guard released else {
                self.recoveryStatus = .failed("ActivityKit has not released the previous Live Activity.")
                self.record("Old activities still active; replacement deferred. \(self.diagnosticSummary)")
                return
            }
            self.blockedActivityIDs.subtract(activityIDs)

            await self.requestReplacement(
                state: state,
                leadingItem: leadingItem,
                selectedMetric: selectedMetric,
                at: date,
                generation: generation
            )
            if repairsPresentation, self.activity != nil {
                let activated = await self.waitForReplacementActivation(generation: generation)
                guard !Task.isCancelled, self.lifecycleGeneration == generation else { return }
                if activated {
                    self.pendingPresentationRepair = false
                    self.record("Replacement accepted; restoring PiP. \(self.diagnosticSummary)")
                } else {
                    self.recoveryStatus = .failed("The replacement Live Activity did not become active.")
                    self.record("Replacement activation was not confirmed; \(self.diagnosticSummary)")
                }
            }
        }
    }

    /// Repairs an activity as soon as the app becomes interactive again. Starting
    /// a Live Activity is foreground-only, so this is the first reliable moment to
    /// replace one that iOS ended while the process was suspended.
    func recoverAfterEnteringForeground(
        snapshot: PowerSnapshot,
        leadingItem: LiveActivityLeadingItem,
        selectedMetric: LiveActivityMetric,
        minimalMetric: LiveActivityMetric
    ) {
        guard lifecycleTask == nil else { return }
        enabled = true
        synchronizeActivityWithSystem()
        let needsReplacement: Bool
        if let activity {
            switch activity.activityState {
            case .active, .stale:
                // A long sampling gap makes the presentation stale, but does not
                // itself mean ActivityKit is broken. Reuse it with the next sample.
                needsReplacement = needsForegroundRecovery
            case .pending:
                needsReplacement = needsForegroundRecovery || Date.now.timeIntervalSince(lastRequestAt)
                    >= Self.operationTimeoutSeconds
            case .ended, .dismissed:
                needsReplacement = true
            @unknown default:
                needsReplacement = true
            }
        } else {
            needsReplacement = true
        }

        if needsReplacement || restartOnForeground {
            restart(snapshot: snapshot,
                    leadingItem: leadingItem,
                    selectedMetric: selectedMetric,
                    minimalMetric: minimalMetric,
                    repairsPresentation: false)
        } else {
            reconcile(snapshot: snapshot,
                      leadingItem: leadingItem,
                      selectedMetric: selectedMetric,
                      minimalMetric: minimalMetric,
                      enabled: true,
                      forceUpdate: true)
        }
    }

    func endIfNeeded() {
        prePiPActivityID = nil
        preferenceRestartTask?.cancel()
        preferenceRestartTask = nil
        // The disabled sensor tick must not repeatedly cancel an in-progress stop.
        guard enabled || activity != nil || lifecycleTask != nil else { return }
        enabled = false
        pendingPresentationRepair = false
        presentationRepairFailed = false
        needsForegroundRecovery = false
        restartOnForeground = false
        // Capture every ID before clearing local state. Older recovery races could
        // leave more than one activity behind, and ending only `.first` allowed the
        // remainder to consume the system activity limit.
        let activityIDs = allKnownActivityIDs()
        retiredActivityIDs.formUnion(activityIDs)
        blockedActivityIDs.formUnion(activityIDs)
        lifecycleGeneration &+= 1
        lifecycleTask?.cancel()
        lifecycleTask = nil
        resetLocalActivity()
        recoveryStatus = .idle
        record("Stopped by user")
        scheduleEnds(for: activityIDs)
        finishPresentationRestart?()
    }

    private func requestActivity(
        state: MiniWattsActivityAttributes.ContentState,
        leadingItem: LiveActivityLeadingItem,
        selectedMetric: LiveActivityMetric,
        at date: Date
    ) {
        guard enabled, automaticRecoveryCount <= 2 else { return }
        guard ongoingActivityIDs(in: blockedActivityIDs).isEmpty else { return }
        guard Self.areActivitiesEnabled else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        do {
            let requested = try Activity.request(
                attributes: MiniWattsActivityAttributes(startedAt: date),
                content: content(for: state, at: date),
                pushType: nil
            )
            adopt(requested)
            lastRequestAt = date
            nextUpdateAt = ContinuousClock.now.advanced(by: Self.updateInterval)
            lastLeadingItem = leadingItem
            lastMetric = selectedMetric
            schedulePendingStateTimeout(for: requested.id)
            reportRequested(requested)
        } catch {
            // Live Activities can be disabled or the system-wide activity limit
            // can be full. Back off instead of repeating a failing system request
            // every sensor tick; the explicit restart button remains available.
            lastRequestAt = .now
            recoveryStatus = .failed(String(describing: error))
            record("Request failed: \(String(describing: error))")
        }
    }

    private func allKnownActivityIDs() -> Set<String> {
        Set(
            Activity<MiniWattsActivityAttributes>.activities.map(\.id)
                + [activity?.id].compactMap { $0 }
        ).union(blockedActivityIDs)
    }

    private func ongoingActivityIDs(in ids: Set<String>) -> Set<String> {
        Set(Activity<MiniWattsActivityAttributes>.activities.filter {
            ids.contains($0.id) && Self.isOngoing($0.activityState)
        }.map(\.id))
    }

    private func waitForReplacementActivation(generation: Int) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: Self.operationTimeout)
        while !Task.isCancelled && lifecycleGeneration == generation {
            guard let activity else { return false }
            switch activity.activityState {
            case .active, .stale:
                // Give the new presentation a turn before AVKit starts again.
                try? await Task.sleep(for: .milliseconds(350))
                return !Task.isCancelled && lifecycleGeneration == generation
            case .ended, .dismissed: return false
            case .pending: break
            @unknown default: return false
            }
            if clock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    private func waitForSystemRelease(of activityIDs: Set<String>, generation: Int) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: Self.systemReleaseTimeout)
        var consecutiveEmptyChecks = 0

        while !Task.isCancelled && lifecycleGeneration == generation {
            let oldActivityIDs = ongoingActivityIDs(in: activityIDs)

            if oldActivityIDs.isEmpty {
                consecutiveEmptyChecks += 1
                if consecutiveEmptyChecks >= 3 { return true }
            } else {
                consecutiveEmptyChecks = 0
                scheduleEnds(for: oldActivityIDs)
            }
            if clock.now >= deadline {
                // Creating another activity while an old one is still active
                // can leave a Lock Screen card without repairing the island.
                return false
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    private func requestReplacement(
        state: MiniWattsActivityAttributes.ContentState,
        leadingItem: LiveActivityLeadingItem,
        selectedMetric: LiveActivityMetric,
        at date: Date,
        generation: Int
    ) async {
        var lastErrorDescription = "ActivityKit did not accept the request."

        for attempt in 0..<Self.replacementAttemptCount {
            guard !Task.isCancelled,
                  lifecycleGeneration == generation else { return }
            guard ongoingActivityIDs(in: blockedActivityIDs).isEmpty else {
                recoveryStatus = .failed("ActivityKit has not released the previous Live Activity.")
                return
            }
            guard Self.areActivitiesEnabled else {
                recoveryStatus = .failed("Live Activities are disabled by the system.")
                return
            }
            guard UIApplication.shared.applicationState == .active else {
                needsForegroundRecovery = true
                recoveryStatus = .failed("MiniWatts left the foreground before restart completed.")
                return
            }

            do {
                record("Requesting replacement, attempt \(attempt + 1)")
                let currentState = latestState ?? state
                let requested = try Activity.request(
                    attributes: MiniWattsActivityAttributes(startedAt: .now),
                    content: content(for: currentState, at: .now),
                    pushType: nil
                )
                guard !Task.isCancelled, lifecycleGeneration == generation else {
                    scheduleEnds(for: [requested.id])
                    return
                }
                adopt(requested)
                lastRequestAt = .now
                nextUpdateAt = ContinuousClock.now.advanced(by: Self.updateInterval)
                lastLeadingItem = currentState.leadingItem ?? leadingItem
                lastMetric = currentState.selectedMetric
                schedulePendingStateTimeout(for: requested.id)
                reportRequested(requested)
                return
            } catch {
                lastErrorDescription = String(describing: error)
                lastRequestAt = .now
                record("Request failed: \(lastErrorDescription)")
            }

            guard attempt + 1 < Self.replacementAttemptCount else { break }
            // A system slot that was released late is the common recoverable case.
            // Increasing delays avoid hammering ActivityKit while still healing in
            // the same app process, which the old fixed delay could not do.
            let delay = 400 * (attempt + 1)
            try? await Task.sleep(for: .milliseconds(delay))
        }

        guard !Task.isCancelled, lifecycleGeneration == generation else { return }
        recoveryStatus = .failed(lastErrorDescription)
    }

    private func reportRequested(_ requested: Activity<MiniWattsActivityAttributes>) {
        // ActivityKit's active state confirms acceptance, not Dynamic Island
        // visibility. Never describe a returned pending request as running.
        if #available(iOS 26.0, *), requested.activityState == .pending {
            recoveryStatus = .restarting
        } else {
            recoveryStatus = .running
        }
        record("Activity \(requested.id): \(requested.activityState)")
    }

    private func scheduleEnds(for ids: Set<String>) {
        let now = Date.now
        for id in ids where endingActivityTokens[id] == nil
            && now >= (endRetryNotBefore[id] ?? .distantPast) {
            let token = UUID()
            endingActivityTokens[id] = token
            endRetryNotBefore[id] = now.addingTimeInterval(4)
            Task.detached { [weak self] in
                await Self.endActivities(withIDs: [id])
                await self?.didEnd(id, token: token)
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.endOperationLease)
                guard !Task.isCancelled else { return }
                self?.expireEndLease(id, token: token)
            }
        }
    }

    private func didEnd(_ id: String, token: UUID) {
        guard endingActivityTokens[id] == token else { return }
        endingActivityTokens.removeValue(forKey: id)
    }

    private func expireEndLease(_ id: String, token: UUID) {
        guard endingActivityTokens[id] == token else { return }
        endingActivityTokens.removeValue(forKey: id)
        record("End call for \(id) exceeded 4 seconds; cleanup may retry")
    }

    private static func isOngoing(_ state: ActivityState) -> Bool {
        switch state {
        case .active, .stale, .pending: return true
        case .ended, .dismissed: return false
        @unknown default: return false
        }
    }

    /// Reacquire framework objects in the concurrent context. Passing only stable
    /// IDs across the actor boundary is required by Swift 6 and also avoids an old
    /// retained wrapper being mistaken for ActivityKit's current system object.
    nonisolated private static func endActivities(withIDs activityIDs: Set<String>) async {
        guard !activityIDs.isEmpty else { return }
        for current in Activity<MiniWattsActivityAttributes>.activities
            where activityIDs.contains(current.id) {
            await current.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// Keeps the cached object aligned with ActivityKit's current activity list.
    /// A force-quit used to repair this accidentally because `init` rebuilt the
    /// cache from this list; doing the same reconciliation continuously makes the
    /// controller self-healing while the process stays alive.
    private func synchronizeActivityWithSystem() {
        guard lifecycleTask == nil else { return }
        let currentActivities = Activity<MiniWattsActivityAttributes>.activities.filter {
            guard !retiredActivityIDs.contains($0.id) else { return false }
            switch $0.activityState {
            case .active, .stale, .pending: return true
            case .ended, .dismissed: return false
            @unknown default: return false
            }
        }

        if let activity {
            switch activity.activityState {
            case .ended, .dismissed:
                resetLocalActivity()
            case .active, .stale, .pending:
                if let current = currentActivities.first(where: { $0.id == activity.id }) {
                    adopt(current)
                    return
                }
                guard Date.now.timeIntervalSince(lastRequestAt) >= Self.requestGraceInterval else {
                    return
                }
                resetLocalActivity()
            @unknown default:
                resetLocalActivity()
            }
        }

        if let current = currentActivities.first {
            adopt(current)
            lastLeadingItem = nil
            lastMetric = nil
            recoveryStatus = .running
        }
    }

    private func adopt(_ activity: Activity<MiniWattsActivityAttributes>) {
        let changedActivity = self.activity?.id != activity.id
        self.activity = activity
        guard changedActivity || activityStateTask == nil else { return }
        observeStateUpdates(for: activity)
    }

    private func observeStateUpdates(for observed: Activity<MiniWattsActivityAttributes>) {
        activityStateTask?.cancel()
        let activityID = observed.id
        activityStateTask = Task { @MainActor [weak self] in
            for await state in observed.activityStateUpdates {
                guard !Task.isCancelled,
                      let self,
                      self.activity?.id == activityID else { return }
                switch state {
                case .active:
                    // The limit applies to consecutive failed pending starts,
                    // not to unrelated incidents over the whole app lifetime.
                    self.automaticRecoveryCount = 0
                    self.pendingStateTimeoutTask?.cancel()
                    self.pendingStateTimeoutTask = nil
                    self.pendingStateActivityID = nil
                    self.recoveryStatus = .running
                    self.record("Activity \(activityID): active (system accepted)")
                case .stale:
                    // A stale activity can still accept the next reading.
                    break
                case .ended, .dismissed:
                    self.retiredActivityIDs.insert(activityID)
                    self.resetLocalActivity()
                    self.recoveryStatus = .idle
                    self.record("Activity \(activityID): \(state)")
                case .pending:
                    self.schedulePendingStateTimeout(for: activityID)
                @unknown default:
                    self.resetLocalActivity()
                }
            }
        }
    }

    private func schedulePendingStateTimeout(for activityID: String) {
        // Repeated one-second samples must not postpone this deadline forever.
        guard pendingStateActivityID != activityID else { return }
        pendingStateTimeoutTask?.cancel()
        pendingStateActivityID = activityID
        pendingStateTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.operationTimeout)
            guard !Task.isCancelled,
                  let self,
                  self.activity?.id == activityID,
                  let state = self.latestState else { return }
            if #available(iOS 26.0, *) {
                guard self.activity?.activityState == .pending else { return }
            } else {
                return
            }
            self.automaticRecoveryCount += 1
            self.record("Pending deadline expired for \(activityID)")
            guard self.automaticRecoveryCount <= 2 else {
                self.recoveryStatus = .failed("ActivityKit repeatedly left new activities pending.")
                return
            }
            self.beginRestart(state: state,
                              leadingItem: self.lastLeadingItem ?? .statusIcon,
                              selectedMetric: self.lastMetric ?? .chargingPower,
                              at: .now)
        }
    }

    private func resetLocalActivity() {
        activity = nil
        lastRequestAt = .distantPast
        scheduledUpdate?.cancel()
        scheduledUpdate = nil
        nextUpdateAt = .now
        lastLeadingItem = nil
        lastMetric = nil
        pendingUpdate = nil
        pendingUpdateEnqueuedAt = nil
        updateGeneration &+= 1
        updateInFlight = false
        inFlightActivityID = nil
        updateTimeoutTask?.cancel()
        updateTimeoutTask = nil
        activityStateTask?.cancel()
        activityStateTask = nil
        pendingStateTimeoutTask?.cancel()
        pendingStateTimeoutTask = nil
        pendingStateActivityID = nil
    }

    private func beginUpdatingIfNeeded() {
        guard lifecycleTask == nil, !needsForegroundRecovery, !updateInFlight, scheduledUpdate == nil,
              let content = pendingUpdate,
              let activity else { return }

        switch activity.activityState {
        case .active, .stale:
            break
        case .pending:
            schedulePendingStateTimeout(for: activity.id)
            return
        case .ended, .dismissed:
            resetLocalActivity()
            return
        @unknown default:
            resetLocalActivity()
            return
        }

        let enqueuedAt = pendingUpdateEnqueuedAt ?? .now
        let startedAt = Date.now
        // A scheduled send can wake minutes after the app was suspended.
        // Let a new reading go first instead of consuming its slot with old data.
        if startedAt.timeIntervalSince(enqueuedAt) >= Self.staleInterval {
            pendingUpdate = nil
            pendingUpdateEnqueuedAt = nil
            record("Discarded queued Live Activity update after suspension")
            return
        }
        nextUpdateAt = ContinuousClock.now.advanced(by: Self.updateInterval)
        let sampledAt = content.state.sampledAt
        pendingUpdate = nil
        pendingUpdateEnqueuedAt = nil
        updateGeneration &+= 1
        let generation = updateGeneration
        let activityID = activity.id
        updateInFlight = true
        inFlightActivityID = activityID

        updateTimeoutTask?.cancel()
        updateTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.operationTimeout)
            guard !Task.isCancelled else { return }
            self?.finishUpdateAttempt(
                generation: generation,
                activityID: activityID,
                succeeded: false,
                sampledAt: sampledAt,
                enqueuedAt: enqueuedAt,
                startedAt: startedAt
            )
        }

        // Do not await this from the main-actor coalescer. If ActivityKit wedges,
        // the independent watchdog above is still able to replace the activity.
        Task.detached { [weak self] in
            guard let current = Activity<MiniWattsActivityAttributes>.activities
                .first(where: { $0.id == activityID }) else {
                await self?.finishUpdateAttempt(
                    generation: generation,
                    activityID: activityID,
                    succeeded: false,
                    sampledAt: sampledAt,
                    enqueuedAt: enqueuedAt,
                    startedAt: startedAt
                )
                return
            }
            await current.update(content)
            await self?.finishUpdateAttempt(
                generation: generation,
                activityID: activityID,
                succeeded: true,
                sampledAt: sampledAt,
                enqueuedAt: enqueuedAt,
                startedAt: startedAt
            )
        }
    }

    private func finishUpdateAttempt(
        generation: Int,
        activityID: String,
        succeeded: Bool,
        sampledAt: Date?,
        enqueuedAt: Date,
        startedAt: Date
    ) {
        let trace = LiveActivityUpdateTrace(
            activityID: activityID,
            sampledAt: sampledAt,
            enqueuedAt: enqueuedAt,
            startedAt: startedAt,
            finishedAt: .now,
            returned: succeeded
        )
        // A background timeout may just be a slow system reply. If that exact
        // operation eventually finishes before any replacement/stop, resume the
        // existing pipeline instead of requiring a foreground visit for a blip.
        if succeeded, enabled, needsForegroundRecovery,
           lifecycleTask == nil, updateGeneration == generation,
           activity?.id == activityID {
            onUpdateTrace?(trace)
            needsForegroundRecovery = false
            record("Delayed update completed; existing activity resumed")
            if let latestState, latestState.sampledAt != sampledAt {
                pendingUpdate = content(for: latestState, at: .now)
                pendingUpdateEnqueuedAt = .now
            }
            if pendingUpdate != nil { beginUpdatingIfNeeded() }
            return
        }
        guard updateGeneration == generation,
              updateInFlight,
              inFlightActivityID == activityID else { return }
        onUpdateTrace?(trace)

        updateTimeoutTask?.cancel()
        updateTimeoutTask = nil
        updateInFlight = false
        inFlightActivityID = nil

        if succeeded {
            if pendingUpdate != nil { beginUpdatingIfNeeded() }
            return
        }

        record("Update deadline/failure for \(activityID)")

        guard let state = latestState else {
            resetLocalActivity()
            return
        }
        beginRestart(state: state,
                     leadingItem: lastLeadingItem ?? .statusIcon,
                     selectedMetric: lastMetric ?? .chargingPower,
                     at: .now)
    }

    private func content(for state: MiniWattsActivityAttributes.ContentState,
                         at date: Date) -> ActivityContent<MiniWattsActivityAttributes.ContentState> {
        ActivityContent(
            state: state,
            // Changing a display option must not make an old sensor sample fresh.
            staleDate: min(date, state.sampledAt ?? date).addingTimeInterval(Self.staleInterval),
            relevanceScore: effectiveScore
        )
    }

    private func contentState(
        from snapshot: PowerSnapshot,
        leadingItem: LiveActivityLeadingItem,
        selectedMetric: LiveActivityMetric,
        minimalMetric: LiveActivityMetric
    ) -> MiniWattsActivityAttributes.ContentState {
        let power: (watts: Double?, isBatterySide: Bool)
        switch snapshot.externalConnectionObservation {
        case true: power = snapshot.chargingPower
        case false: power = (snapshot.batteryWatts.map(abs), true)
        case nil: power = (nil, false)
        }
        // A preference change may re-present the current snapshot immediately;
        // never attach a summary from a different sensor sample to it.
        var summary = telemetry?.sampledAt == snapshot.date ? telemetry : nil
        summary?.showsTemperatureTrend = showsTemperatureTrend
        return MiniWattsActivityAttributes.ContentState(
            chargeWatts: power.watts,
            powerIsBatterySide: power.isBatterySide,
            externalConnected: snapshot.externalConnectionObservation,
            batteryPercent: snapshot.percent,
            cpuUsagePercent: snapshot.cpuUsagePercent,
            downloadBytesPerSecond: snapshot.downloadBytesPerSecond,
            uploadBytesPerSecond: snapshot.uploadBytesPerSecond,
            socTemperature: snapshot.socTemperature,
            batteryTemperature: snapshot.batteryTemperature,
            hottestTemperature: snapshot.hottestSensor?.value,
            hottestSensorName: snapshot.hottestSensor?.name,
            sampledAt: snapshot.date,
            leadingItem: leadingItem,
            selectedMetric: selectedMetric,
            minimalMetric: minimalMetric,
            isWireless: snapshot.isWirelessInput,
            telemetry: summary
        )
    }
}
