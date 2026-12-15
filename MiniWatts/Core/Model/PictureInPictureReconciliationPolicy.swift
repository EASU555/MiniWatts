/// AVKit may temporarily suspend PiP or report a transition after the app has
/// returned to the foreground. Neither is proof that the session was stopped.
nonisolated enum PictureInPictureReconciliationPolicy {
    enum ForegroundAction: Equatable {
        case wait, completeStart, failOrphanedStart, retryStart, adoptActive, checkStopped
    }

    static func foreground(isStarting: Bool, startTaskExists: Bool,
                           localActive: Bool, systemActive: Bool,
                           systemSuspended: Bool, startExpired: Bool = false) -> ForegroundAction {
        if isStarting {
            if systemActive { return .completeStart }
            if systemSuspended { return .wait }
            if startExpired { return .retryStart }
            if startTaskExists { return .wait }
            return .failOrphanedStart
        }
        if systemSuspended { return .wait }
        if systemActive && !localActive { return .adoptActive }
        if !systemActive && localActive { return .checkStopped }
        return .wait
    }

    static func shouldRecoverStopped(localActive: Bool, isStarting: Bool,
                                     isStopping: Bool, systemActive: Bool,
                                     systemSuspended: Bool) -> Bool {
        localActive && !isStarting && !isStopping && !systemActive && !systemSuspended
    }
}

/// The hidden video-call surface has no media to play. Only the sample-buffer
/// monitor and the bounded compatibility retry need a playback session.
nonisolated enum PiPStartRoute: String {
    case windowOnly, playback, playbackFallback

    static func initial(hiddenCarrier: Bool) -> Self {
        hiddenCarrier ? .windowOnly : .playback
    }

    func initialHiddenSize(autoHide: Bool, restoring: Bool, wasHidden: Bool) -> Bool {
        self == .windowOnly && (restoring ? wasHidden : autoHide)
    }

    var needsAudioActivation: Bool { self != .windowOnly }
    var readinessTimeout: Duration { self == .windowOnly ? .milliseconds(1500) : .seconds(4) }
}

/// One foreground retry per explicit start. The clock continues while iOS
/// suspends the app, unlike a loop counting completed sleeps.
nonisolated struct PictureInPictureStartRecovery {
    private var deadline: ContinuousClock.Instant?
    private var retryAvailable = false
    private(set) var retryPending = false

    mutating func begin(at now: ContinuousClock.Instant = .now) {
        retryAvailable = true
        retryPending = false
        armDeadline(at: now)
    }

    mutating func armDeadline(at now: ContinuousClock.Instant = .now) {
        deadline = now.advanced(by: .seconds(5))
    }

    func expired(at now: ContinuousClock.Instant = .now) -> Bool {
        guard let deadline else { return false }
        return now >= deadline
    }

    mutating func deferInterruptedStart() {
        deadline = nil
        retryPending = retryAvailable
    }

    mutating func consumeRetry(at now: ContinuousClock.Instant = .now) -> Bool {
        guard retryPending else { return false }
        retryPending = false
        retryAvailable = false
        armDeadline(at: now)
        return true
    }

    mutating func cancel() { self = Self() }
}
