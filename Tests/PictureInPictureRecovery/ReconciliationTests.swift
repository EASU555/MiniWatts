import Foundation

@main struct ReconciliationTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
    }

    static func main() {
        typealias Policy = PictureInPictureReconciliationPolicy
        let hidden = PiPStartRoute.initial(hiddenCarrier: true)
        let readings = PiPStartRoute.initial(hiddenCarrier: false)
        check(!hidden.needsAudioActivation && readings.needsAudioActivation,
              "Hidden PiP must leave playback alone, visible readings retain playback")
        check(hidden.initialHiddenSize(autoHide: true, restoring: false, wasHidden: false),
              "Auto-hide should request the small window before presentation")
        check(!hidden.initialHiddenSize(autoHide: false, restoring: false, wasHidden: true),
              "A new manual start inherited a previous hidden window")
        check(!hidden.initialHiddenSize(autoHide: true, restoring: true, wasHidden: false) &&
              hidden.initialHiddenSize(autoHide: false, restoring: true, wasHidden: true),
              "Recovery must preserve the actual window state")
        check(PiPStartRoute.playbackFallback.needsAudioActivation &&
              !PiPStartRoute.playbackFallback.initialHiddenSize(autoHide: true, restoring: false, wasHidden: false) &&
              !readings.initialHiddenSize(autoHide: true, restoring: false, wasHidden: false),
              "A playback start must use normal geometry")
        check(hidden.readinessTimeout < PiPStartRoute.playbackFallback.readinessTimeout,
              "An unavailable window-only route must relinquish startup promptly")
        let start = ContinuousClock.now
        var recovery = PictureInPictureStartRecovery()
        recovery.begin(at: start)
        check(!recovery.expired(at: start.advanced(by: .seconds(2))),
              "A normal transition should be allowed to finish")
        let expired = recovery.expired(at: start.advanced(by: .seconds(184)))
        check(Policy.foreground(isStarting: true, startTaskExists: true,
                                localActive: false, systemActive: false,
                                systemSuspended: false, startExpired: expired) == .retryStart,
              "An old sleeping task kept an interrupted start alive")
        check(Policy.foreground(isStarting: true, startTaskExists: true,
                                localActive: false, systemActive: true,
                                systemSuspended: false, startExpired: expired) == .completeStart,
              "An active system window must win over a timeout")
        check(Policy.foreground(isStarting: true, startTaskExists: true,
                                localActive: false, systemActive: false,
                                systemSuspended: true, startExpired: expired) == .wait,
              "A suspended window was restarted")
        recovery.deferInterruptedStart()
        check(recovery.consumeRetry(), "Interrupted start did not retry in the foreground")
        recovery.deferInterruptedStart()
        check(!recovery.consumeRetry(), "Repeated foreground entries caused a retry loop")
        recovery.begin()
        recovery.deferInterruptedStart()
        recovery.cancel()
        check(!recovery.consumeRetry(), "User cancellation reopened PiP")
        print("PASS: interrupted PiP start recovery respects time, cancellation and the retry limit")
        check(Policy.foreground(isStarting: true, startTaskExists: true,
                                localActive: false, systemActive: false,
                                systemSuspended: false) == .wait,
              "A pending AVKit start was failed on foreground return")
        check(Policy.foreground(isStarting: true, startTaskExists: false,
                                localActive: false, systemActive: false,
                                systemSuspended: false) == .failOrphanedStart,
              "An orphaned start was left spinning")
        check(Policy.foreground(isStarting: true, startTaskExists: true,
                                localActive: false, systemActive: true,
                                systemSuspended: false) == .completeStart,
              "An accepted start was not completed")
        check(Policy.foreground(isStarting: false, startTaskExists: false,
                                localActive: true, systemActive: false,
                                systemSuspended: true) == .wait,
              "A suspended session was mistaken for a stop")
        check(Policy.foreground(isStarting: false, startTaskExists: false,
                                localActive: false, systemActive: true,
                                systemSuspended: false) == .adoptActive,
              "An already active system session was not adopted")
        check(!Policy.shouldRecoverStopped(localActive: true, isStarting: false, isStopping: false,
                                           systemActive: true, systemSuspended: false),
              "A stale inactive callback tore down an active session")
        check(!Policy.shouldRecoverStopped(localActive: true, isStarting: false, isStopping: false,
                                           systemActive: false, systemSuspended: true),
              "A system-suspended session was torn down")
        check(!Policy.shouldRecoverStopped(localActive: true, isStarting: false, isStopping: true,
                                           systemActive: false, systemSuspended: false),
              "An explicit stop was replaced by unexpected-stop recovery")
        check(Policy.shouldRecoverStopped(localActive: true, isStarting: false, isStopping: false,
                                          systemActive: false, systemSuspended: false),
              "A confirmed vanished session was not recovered")
        print("PASS: pending starts, stale callbacks, suspension and confirmed PiP stops")
    }
}
