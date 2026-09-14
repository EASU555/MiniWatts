import ActivityKit
import Foundation

/// Starts, updates and ends the user-controlled Live Activity. Charger state does
/// not own its lifetime: unplugging changes the displayed reading, while the user's
/// switch is the only thing that dismisses it.
final class ChargeActivityController {
    private var activity: Activity<ChargeActivityAttributes>?
    private var adopted = false
    private var lastSent: ChargeActivityAttributes.ContentState?
    private var lastSentAt: Date = .distantPast
    private var lastStartAttempt: Date = .distantPast
    private var pendingUpdate: (
        id: String,
        content: ActivityContent<ChargeActivityAttributes.ContentState>
    )?
    private var updateTask: Task<Void, Never>?

    // This is a presentation deadline, not the sampling interval. Updates still
    // arrive every second; thirty seconds avoids a false paused state whenever
    // ActivityKit briefly delays accepting one of them.
    private static let staleAfter: TimeInterval = 30
    private static let minimumInterval: TimeInterval = 1
    private static let retryInterval: TimeInterval = 30

    var isRunning: Bool {
        adoptExistingActivities()
        return activity != nil
    }

    func sync(_ snapshot: PowerSnapshot,
              selectedMetric: LiveActivityMetric,
              enabled: Bool,
              isForeground: Bool) {
        adoptExistingActivities()
        let state = Self.contentState(from: snapshot, selectedMetric: selectedMetric)

        guard enabled else {
            end(with: state, dismissal: .immediate)
            return
        }

        if let activity, activity.activityState == .active || activity.activityState == .stale {
            update(activity, with: state)
        } else if isForeground {
            start(with: state)
        }
    }

    /// A Live Activity may survive process termination. Adopt one existing instance
    /// and close duplicates before deciding whether a new request is necessary.
    private func adoptExistingActivities() {
        guard !adopted else { return }
        adopted = true
        let existing = Activity<ChargeActivityAttributes>.activities
        activity = existing.first
        for id in existing.dropFirst().map(\.id) {
            Task { await Self.end(id, nil, dismissal: .immediate) }
        }
    }

    private func start(with state: ChargeActivityAttributes.ContentState) {
        guard state.date.timeIntervalSince(lastStartAttempt) >= Self.retryInterval,
              ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        lastStartAttempt = state.date
        do {
            activity = try Activity.request(
                attributes: ChargeActivityAttributes(startedAt: state.date,
                                                     startPercent: state.batteryPercent),
                content: content(for: state),
                pushType: nil)
            lastSent = state
            lastSentAt = state.date
        } catch {
            // ActivityKit may refuse because activities are disabled, the app is no
            // longer frontmost, or the system activity limit has been reached.
        }
    }

    private func update(_ activity: Activity<ChargeActivityAttributes>,
                        with state: ChargeActivityAttributes.ContentState) {
        guard state.date.timeIntervalSince(lastSentAt) >= Self.minimumInterval else { return }
        lastSent = state
        lastSentAt = state.date
        let id = activity.id
        let content = content(for: state)
        pendingUpdate = (id, content)
        beginUpdatingIfNeeded()
    }

    private func end(with state: ChargeActivityAttributes.ContentState,
                     dismissal: ActivityUIDismissalPolicy) {
        guard let activity else { return }
        self.activity = nil
        lastSent = nil
        lastSentAt = .distantPast
        pendingUpdate = nil
        updateTask?.cancel()
        updateTask = nil
        let id = activity.id
        let final = ActivityContent(state: state, staleDate: nil)
        Task { await Self.end(id, final, dismissal: dismissal) }
    }

    private func beginUpdatingIfNeeded() {
        guard updateTask == nil else { return }
        updateTask = Task { [weak self] in
            await self?.drainPendingUpdates()
        }
    }

    /// ActivityKit may need longer than one sensor tick to accept an update. Keep
    /// just the newest pending value instead of accumulating detached tasks.
    private func drainPendingUpdates() async {
        while !Task.isCancelled, let pendingUpdate {
            self.pendingUpdate = nil
            let didUpdate = await Self.update(pendingUpdate.id, pendingUpdate.content)
            if !didUpdate, activity?.id == pendingUpdate.id {
                activity = nil
                lastSent = nil
                lastSentAt = .distantPast
            }
        }
        updateTask = nil
        if pendingUpdate != nil {
            beginUpdatingIfNeeded()
        }
    }

    @concurrent
    nonisolated private static func update(
        _ id: String,
        _ content: ActivityContent<ChargeActivityAttributes.ContentState>
    ) async -> Bool {
        guard let activity = activity(id) else { return false }
        await activity.update(content)
        return true
    }

    @concurrent
    nonisolated private static func end(
        _ id: String,
        _ content: ActivityContent<ChargeActivityAttributes.ContentState>?,
        dismissal: ActivityUIDismissalPolicy
    ) async {
        await activity(id)?.end(content, dismissalPolicy: dismissal)
    }

    nonisolated private static func activity(
        _ id: String
    ) -> Activity<ChargeActivityAttributes>? {
        Activity<ChargeActivityAttributes>.activities.first { $0.id == id }
    }

    private func content(
        for state: ChargeActivityAttributes.ContentState
    ) -> ActivityContent<ChargeActivityAttributes.ContentState> {
        ActivityContent(state: state,
                        staleDate: state.date.addingTimeInterval(Self.staleAfter),
                        relevanceScore: 1)
    }

    private static func contentState(
        from snapshot: PowerSnapshot,
        selectedMetric: LiveActivityMetric
    ) -> ChargeActivityAttributes.ContentState {
        let reading = ChargeReading(snapshot)
        return ChargeActivityAttributes.ContentState(
            date: snapshot.date,
            watts: reading.watts,
            powerIsBatterySide: reading.source == .intoBattery || reading.source == .fromBattery,
            externalConnected: snapshot.externalConnected,
            batteryPercent: snapshot.percent,
            socTemperature: snapshot.socTemperature,
            batteryTemperature: snapshot.batteryTemperature,
            hottestTemperature: snapshot.hottestSensor?.value,
            hottestSensorName: snapshot.hottestSensor?.name,
            selectedMetric: selectedMetric,
            isWireless: reading.isWireless
        )
    }
}
