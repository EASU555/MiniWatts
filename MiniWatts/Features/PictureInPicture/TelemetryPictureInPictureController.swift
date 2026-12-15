import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Observation
import SwiftUI
import UIKit

nonisolated enum TelemetryPictureInPictureLayout: String, CaseIterable, Identifiable {
    case together
    case separatePages

    var id: Self { self }
}

nonisolated enum TelemetryPictureInPictureContentMode: String, CaseIterable, Identifiable {
    case liveReadings
    case hiddenCarrier

    var id: Self { self }
}

nonisolated enum TelemetryTemperatureSelection: String, CaseIterable, Identifiable {
    case all
    case soc
    case battery
    case charger
    case hottest

    var id: Self { self }
}

nonisolated enum TelemetrySystemThermalState: Int, Hashable {
    case nominal
    case fair
    case serious
    case critical

    init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .nominal
        }
    }
}

nonisolated struct TelemetryFrameData: Hashable {
    let date: Date
    let externalConnected: Bool
    let externalConnectionObservation: Bool?
    let isWireless: Bool
    let chargeWatts: Double?
    let powerIsBatterySide: Bool
    let batteryPercent: Int?
    let socTemperature: Double?
    let batteryTemperature: Double?
    let chargerTemperature: Double?
    let hottestTemperature: Double?
    let hottestSensorName: String?
    let systemThermalState: TelemetrySystemThermalState

    init(snapshot: PowerSnapshot, thermalState: ProcessInfo.ThermalState) {
        let power = snapshot.chargingPower
        date = snapshot.date
        externalConnected = snapshot.externalConnected
        externalConnectionObservation = snapshot.externalConnectionObservation
        isWireless = snapshot.isWirelessInput
        chargeWatts = snapshot.externalConnectionObservation == nil ? nil : power.watts
        powerIsBatterySide = power.isBatterySide
        batteryPercent = snapshot.percent
        socTemperature = snapshot.socTemperature
        batteryTemperature = snapshot.batteryTemperature
        chargerTemperature = snapshot.chargerTemperature
        hottestTemperature = snapshot.hottestSensor?.value
        hottestSensorName = snapshot.hottestSensor?.name
        systemThermalState = TelemetrySystemThermalState(thermalState)
    }
}

/// Owns either the one-frame-per-second telemetry stream or a video-call PiP
/// surface that iOS can shrink below the AVPlayerLayer minimum. PiP is user
/// initiated; while either route remains active, RootView keeps PowerMonitor's
/// sensor tick alive in the background.
@Observable
@MainActor
final class TelemetryPictureInPictureController: NSObject {
    private static let showPowerKey = "pictureInPictureShowPower"
    private static let showTemperaturesKey = "pictureInPictureShowTemperatures"
    private static let layoutKey = "pictureInPictureLayout"
    private static let temperatureSelectionKey = "pictureInPictureTemperatureSelection"
    private static let contentModeKey = "pictureInPictureContentMode"
    private static let automaticallyHideKey = "pictureInPictureAutomaticallyHideOnStart"
    private static let frameSize = CGSize(width: 640, height: 360)
    private static let visibleVideoCallSize = CGSize(width: 300, height: 168.75)
    private static let hiddenVideoCallSize = CGSize(width: 300, height: 0.1)

    var showPower: Bool {
        didSet {
            guard showPower != oldValue else { return }
            UserDefaults.standard.set(showPower, forKey: Self.showPowerKey)
            renderLatest()
        }
    }

    var showTemperatures: Bool {
        didSet {
            guard showTemperatures != oldValue else { return }
            UserDefaults.standard.set(showTemperatures, forKey: Self.showTemperaturesKey)
            renderLatest()
        }
    }

    var layout: TelemetryPictureInPictureLayout {
        didSet {
            guard layout != oldValue else { return }
            UserDefaults.standard.set(layout.rawValue, forKey: Self.layoutKey)
            renderLatest()
        }
    }

    var temperatureSelection: TelemetryTemperatureSelection {
        didSet {
            guard temperatureSelection != oldValue else { return }
            UserDefaults.standard.set(
                temperatureSelection.rawValue,
                forKey: Self.temperatureSelectionKey
            )
            renderLatest()
        }
    }

    var contentMode: TelemetryPictureInPictureContentMode {
        didSet {
            guard contentMode != oldValue else { return }
            startRecovery.cancel()
            cancelPendingAutomaticHide()
            ProblemReportRecorder.shared.record("pip", "mode=\(contentMode.rawValue)")
            UserDefaults.standard.set(contentMode.rawValue, forKey: Self.contentModeKey)
            if keepsSensorSamplingActive {
                pendingPipelineRebuild = true
                stop()
            } else {
                rebuildRenderingPipeline()
            }
        }
    }

    var automaticallyHideOnStart: Bool {
        didSet {
            guard automaticallyHideOnStart != oldValue else { return }
            UserDefaults.standard.set(automaticallyHideOnStart, forKey: Self.automaticallyHideKey)
            recordState("automatic hide enabled=\(automaticallyHideOnStart)")
            if !automaticallyHideOnStart { cancelPendingAutomaticHide() }
        }
    }

    private(set) var isActive = false {
        didSet { if oldValue != isActive { recordState("active=\(isActive)") } }
    }
    private(set) var isStarting = false {
        didSet { if oldValue != isStarting { recordState("starting=\(isStarting)") } }
    }
    private(set) var isStopping = false {
        didSet { if oldValue != isStopping { recordState("stopping=\(isStopping)") } }
    }
    private(set) var isPossible = false {
        didSet { if oldValue != isPossible { recordState("possible=\(isPossible)") } }
    }
    /// Records the requested content geometry, not an OS-confirmed visibility.
    private(set) var isVisuallyHidden = false {
        didSet { if oldValue != isVisuallyHidden { recordState("hidden=\(isVisuallyHidden)") } }
    }
    private(set) var errorMessage: LocalizedStringResource? {
        didSet { if let errorMessage { recordState("error: \(String(localized: errorMessage))") } }
    }

    private func recordState(_ message: String) {
        ProblemReportRecorder.shared.record("pip", message)
    }

    var diagnosticSummary: String {
        "mode=\(contentMode.rawValue) active=\(isActive) starting=\(isStarting) "
            + "stopping=\(isStopping) possible=\(isPossible) hidden=\(isVisuallyHidden) "
            + "autoHide=\(automaticallyHideOnStart) autoHidePending=\(automaticHideIntent.isPending) "
            + "systemActive=\(pictureInPictureController?.isPictureInPictureActive.description ?? "none") "
            + "systemSuspended=\(pictureInPictureController?.isPictureInPictureSuspended.description ?? "none") "
            + "sourceReady=\(sourceIsReady) foregroundRetry=\(startRecovery.retryPending) "
            + "route=\(startRoute.rawValue) playbackByApp=\(ownsPlaybackSession) "
            + "activityRepair=\(activityRecoveryResume != nil) resumePending=\(resumeAfterActivityRecoveryPending) "
            + "power=\(showPower) temperatures=\(showTemperatures) "
            + "layout=\(layout.rawValue) component=\(temperatureSelection.rawValue) "
            + "lastFrameSample=\(latestData?.date.timeIntervalSince1970.description ?? "none") "
            + "error=\(errorMessage.map { String(localized: $0) } ?? "none")"
    }

    @ObservationIgnored private(set) var displayLayer = AVSampleBufferDisplayLayer()
    @ObservationIgnored private var videoCallContentController: AVPictureInPictureVideoCallViewController?
    @ObservationIgnored private var videoCallSourceView: UIView?
    @ObservationIgnored private var videoCallContentView: UIView?
    @ObservationIgnored private var pictureInPictureController: AVPictureInPictureController?
    @ObservationIgnored private var pictureInPicturePossibleObservation: NSKeyValueObservation?
    @ObservationIgnored private var pictureInPictureActiveObservation: NSKeyValueObservation?
    @ObservationIgnored private var pictureInPictureSuspendedObservation: NSKeyValueObservation?
    /// AVKit can omit both terminal start callbacks when a previous PiP session was
    /// interrupted by force-quitting the app. Bound every request so Settings never
    /// remains on an endless spinner, then rebuild the controller once automatically.
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var startAttempt = 0
    @ObservationIgnored private var startRecovery = PictureInPictureStartRecovery()
    @ObservationIgnored private var startRoute = PiPStartRoute.windowOnly
    @ObservationIgnored private var ownsPlaybackSession = false
    /// AVKit occasionally omits `didStop` after an interrupted system session.
    /// Bound the stop just like the start so a stale controller cannot make every
    /// later tap a no-op until the process is killed.
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    @ObservationIgnored private var stopAttempt = 0
    @ObservationIgnored private var pendingStartAfterStop = false
    @ObservationIgnored private var deferredStartGeneration = 0
    @ObservationIgnored private var automaticHideTask: Task<Void, Never>?
    @ObservationIgnored private var automaticHideIntent = PictureInPictureAutoHideIntent()
    private struct ActivityRecoveryResume {
        var shouldResume: Bool
        let hidden: Bool
    }
    private var activityRecoveryResume: ActivityRecoveryResume?
    private var isRestoringPresentation = false
    @ObservationIgnored private var hideAfterRecoveryStart = false
    @ObservationIgnored private var resumeAfterActivityRecoveryPending = false
    @ObservationIgnored private var backgroundPulseDisplayLink: CADisplayLink?
    @ObservationIgnored private var lastBackgroundPulseTimestamp: CFTimeInterval = 0
    @ObservationIgnored private var hiddenPulsePhase = false
    @ObservationIgnored private var playbackTimebase: CMTimebase?
    @ObservationIgnored private var pixelBufferPool: CVPixelBufferPool?
    @ObservationIgnored private var videoFormatDescription: CMVideoFormatDescription?
    @ObservationIgnored private var pendingPipelineRebuild = false
    // Kept strongly while PiP is active so SwiftUI dismantling its representable
    // cannot also destroy the layer tree AVKit is still presenting.
    @ObservationIgnored private var sourceView: UIView?
    /// SwiftUI may replace the inline preview while a settings value changes.
    /// Moving the active sample-buffer layer to that replacement interrupts the
    /// content source AVKit is presenting and can leave the PiP window black.
    /// Remember the new host and reattach only after PiP has stopped.
    @ObservationIgnored private weak var pendingSourceView: UIView?
    @ObservationIgnored private var sourceViewWasDismantled = false
    @ObservationIgnored var backgroundPulse: (() -> Void)?
    private(set) var latestData: TelemetryFrameData?

    override init() {
        let defaults = UserDefaults.standard
        showPower = defaults.object(forKey: Self.showPowerKey) as? Bool ?? true
        showTemperatures = defaults.object(forKey: Self.showTemperaturesKey) as? Bool ?? true
        layout = defaults.string(forKey: Self.layoutKey)
            .flatMap(TelemetryPictureInPictureLayout.init(rawValue:)) ?? .together
        temperatureSelection = defaults.string(forKey: Self.temperatureSelectionKey)
            .flatMap(TelemetryTemperatureSelection.init(rawValue:)) ?? .all
        let storedContentMode = defaults.string(forKey: Self.contentModeKey)
        // Build 40 called the blank AVPlayer route `nativeCarrier`. Carry that
        // preference forward into the replacement VideoCall hidden route.
        contentMode = storedContentMode == "nativeCarrier"
            ? .hiddenCarrier
            : storedContentMode.flatMap(TelemetryPictureInPictureContentMode.init(rawValue:))
                ?? .liveReadings
        automaticallyHideOnStart = defaults.object(forKey: Self.automaticallyHideKey) as? Bool ?? true
        super.init()

        configure(displayLayer)
        configurePlaybackTimebase()
    }

    var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    var hasSelectedContent: Bool {
        contentMode == .hiddenCarrier || showPower || showTemperatures
    }
    /// Presentation controls must not offer a start/mode change while the
    /// coordinated ActivityKit repair owns AVKit's release and restore sequence.
    var isRepairingLiveActivity: Bool { activityRecoveryResume != nil || isRestoringPresentation }
    var keepsSensorSamplingActive: Bool {
        BackgroundSamplingPolicy.keepsSampling(pipActive: isActive,
                                               pipStarting: isStarting,
                                               pipStopping: isStopping)
    }

    /// The SwiftUI preview renders itself. The expensive ImageRenderer → CGImage →
    /// pixel-buffer path exists only for an actual or starting system PiP session.
    private var shouldRenderVideoFrames: Bool {
        contentMode == .liveReadings && (isStarting || isActive)
    }

    func attach(to view: UIView) {
        if keepsSensorSamplingActive, sourceView !== view {
            pendingSourceView = view
            return
        }

        let activeSurfaceIsAttached = contentMode == .liveReadings
            ? displayLayer.superlayer === view.layer
            : videoCallSourceView?.superview === view
        let needsAttachment = sourceView !== view || !activeSurfaceIsAttached
        sourceView = view
        pendingSourceView = nil
        sourceViewWasDismantled = false
        if needsAttachment {
            displayLayer.removeFromSuperlayer()
            videoCallSourceView?.removeFromSuperview()
            attachActiveSurface(to: view)
        }
        layoutActiveSurface(in: view.bounds)
        ensurePictureInPictureController()
        if needsAttachment {
            renderLatest()
        }
    }

    func layoutSource(in bounds: CGRect, hostedBy view: UIView) {
        guard sourceView === view else { return }
        layoutActiveSurface(in: bounds)
    }

    func detach(from view: UIView) {
        if pendingSourceView === view {
            pendingSourceView = nil
        }
        guard sourceView === view else { return }
        if keepsSensorSamplingActive {
            sourceViewWasDismantled = true
            return
        }
        displayLayer.removeFromSuperlayer()
        videoCallSourceView?.removeFromSuperview()
        sourceView = nil
        sourceViewWasDismantled = false
        isPossible = false
    }

    func update(snapshot: PowerSnapshot, thermalState: ProcessInfo.ThermalState) {
        latestData = TelemetryFrameData(snapshot: snapshot, thermalState: thermalState)
        guard contentMode == .liveReadings else { return }
        guard sourceView != nil || keepsSensorSamplingActive else { return }
        renderLatest()
    }

    func start() {
        start(retryingInterruptedStart: false)
    }

    private func start(retryingInterruptedStart: Bool) {
        guard isSupported, hasSelectedContent, !keepsSensorSamplingActive,
              activityRecoveryResume == nil else { return }
        if retryingInterruptedStart {
            guard UIApplication.shared.applicationState == .active,
                  startRecovery.consumeRetry() else { return }
            recordState("retrying interrupted start in foreground")
        } else {
            startRecovery.begin()
            recordState("action: start requested; \(diagnosticSummary)")
        }
        cancelPendingAutomaticHide()
        deferredStartGeneration &+= 1
        if pictureInPictureController?.isPictureInPictureActive == true {
            // AVKit still owns a window even though the local active flag was
            // cleared. Release that session before constructing another source.
            recordState("system PiP still active; stopping before restart")
            stop()
            pendingStartAfterStop = true
            return
        }
        errorMessage = nil

        startRoute = .initial(hiddenCarrier: contentMode == .hiddenCarrier)
        do {
            try prepareAudioForStart()
        } catch {
            let failure = error as NSError
            recordState("audio error domain=\(failure.domain) code=\(failure.code)")
            errorMessage = "Picture in Picture audio mode could not start."
            return
        }

        // Keep the presenting source at its normal size during the transition.
        // Only the AVKit content controller gets the initial 0.1 pt request.
        sourceView?.layoutIfNeeded()
        isStarting = true
        rebuildRenderingPipeline(recreateVideoCallCarrier: true)
        if startRoute.initialHiddenSize(autoHide: automaticallyHideOnStart,
                                        restoring: resumeAfterActivityRecoveryPending,
                                        wasHidden: hideAfterRecoveryStart) {
            videoCallContentController?.preferredContentSize = Self.hiddenVideoCallSize
            recordState("window-only start: requested 0.1 pt before presentation")
        }
        renderLatest()
        ensurePictureInPictureController()

        startAttempt &+= 1
        let attempt = startAttempt
        startTask?.cancel()
        startTask = Task { @MainActor [weak self] in
            await self?.performStart(attempt: attempt, repairsRemaining: 1)
        }
    }

    func stop() {
        recordState("action: stop requested")
        startRecovery.cancel()
        cancelPendingAutomaticHide()
        isRestoringPresentation = false
        if activityRecoveryResume != nil {
            activityRecoveryResume?.shouldResume = false
        }
        hideAfterRecoveryStart = false
        resumeAfterActivityRecoveryPending = false
        deferredStartGeneration &+= 1
        pendingStartAfterStop = false
        let cancelledStart = isStarting
        invalidateStartAttempt()
        isStarting = false
        stopBackgroundPulseDriver()
        guard let controller = pictureInPictureController,
              isActive || controller.isPictureInPictureActive else {
            if cancelledStart {
                let previous = pictureInPictureController
                discardPictureInPictureController()
                previous?.stopPictureInPicture()
            }
            completeStopAttempt()
            return
        }

        isStopping = true
        stopAttempt &+= 1
        let attempt = stopAttempt
        controller.stopPictureInPicture()
        scheduleStopWatchdog(attempt: attempt)
    }

    /// Scene suspension pauses the watchdog together with the process. Reconcile
    /// AVKit as soon as MiniWatts returns so an interrupted transition cannot carry
    /// a stale loading state into the next start request.
    func recoverAfterEnteringForeground() {
        if isStopping {
            if pictureInPictureController?.isPictureInPictureActive != true {
                completeStopAttempt()
            } else {
                scheduleStopWatchdog(attempt: stopAttempt)
            }
            return
        }

        let controller = pictureInPictureController
        switch PictureInPictureReconciliationPolicy.foreground(
            isStarting: isStarting, startTaskExists: startTask != nil,
            localActive: isActive,
            systemActive: controller?.isPictureInPictureActive == true,
            systemSuspended: controller?.isPictureInPictureSuspended == true,
            startExpired: startRecovery.expired()
        ) {
        case .completeStart:
            completeStartAttempt(startAttempt)
        case .failOrphanedStart:
            failStartAttempt(startAttempt, message: "Picture in Picture could not start.")
        case .retryStart:
            recordState("foreground: expired unconfirmed start; \(diagnosticSummary)")
            startRecovery.deferInterruptedStart()
            failStartAttempt(startAttempt, message: "Picture in Picture could not start.")
        case .adoptActive:
            startRecovery.cancel()
            recordState("foreground: adopted active system PiP")
            isActive = true
            errorMessage = nil
            restoreHiddenAfterRecoveryStart()
            startBackgroundPulseDriver()
        case .checkStopped:
            if let controller { scheduleUnexpectedStopCheck(for: controller) }
        case .wait:
            // The existing start watchdog remains in charge of a pending start.
            break
        }
        if startRecovery.retryPending, !keepsSensorSamplingActive, !isRepairingLiveActivity {
            start(retryingInterruptedStart: true)
        } else {
            retryActivityRecoveryInForeground()
        }
    }

    private func retryActivityRecoveryInForeground() {
        guard resumeAfterActivityRecoveryPending, activityRecoveryResume == nil,
              !isActive, !isStarting, !isStopping else { return }
        recordState("activity recovery: retrying PiP after foreground return")
        isRestoringPresentation = true
        scheduleDeferredStart()
    }

    /// In-place escape hatch for an AVKit transition that stopped sending
    /// callbacks. This remains available even while the primary button spins.
    func resetAndRestart() {
        startRecovery.cancel()
        recordState("action: reset and restart requested; \(diagnosticSummary)")
        cancelPendingAutomaticHide()
        if isActive && pictureInPictureController?.isPictureInPictureActive != true {
            recoverUnexpectedStop()
        }
        if pictureInPictureController?.isPictureInPictureActive == true || isStopping {
            stop()
            pendingStartAfterStop = true
            return
        }
        invalidateStartAttempt()
        invalidateStopAttempt()
        isStarting = false
        isStopping = false
        isActive = false
        stopBackgroundPulseDriver()
        pictureInPictureController?.stopPictureInPicture()
        if contentMode == .hiddenCarrier {
            applyVideoCallGeometry(hidden: false)
        }
        deactivateAudioSession()
        rebuildRenderingPipeline(recreateVideoCallCarrier: true)
        if contentMode == .liveReadings { renderLatest() }
        ensurePictureInPictureController()
        attachToPendingPreviewIfNeeded()
        errorMessage = nil
        scheduleDeferredStart()
    }

    private func scheduleDeferredStart() {
        deferredStartGeneration &+= 1
        let generation = deferredStartGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self,
                  self.deferredStartGeneration == generation else { return }
            self.isRestoringPresentation = false
            guard !self.keepsSensorSamplingActive else { return }
            if self.resumeAfterActivityRecoveryPending,
               UIApplication.shared.applicationState != .active {
                self.recordState("activity recovery: PiP restart deferred until foreground")
                return
            }
            self.start()
        }
    }

    private func recoverUnexpectedStop() {
        recordState("system PiP disappeared; rebuilding source")
        completeStopAttempt()
        rebuildRenderingPipeline(recreateVideoCallCarrier: true)
        if contentMode == .liveReadings { renderLatest() }
        ensurePictureInPictureController()
        attachToPendingPreviewIfNeeded()
    }

    /// KVO can report an old inactive value during AVKit's presentation or
    /// suspension hand-off. Recheck the same controller after the transition
    /// settles before destroying its source; a real didStop callback is still
    /// handled immediately by the delegate.
    private func scheduleUnexpectedStopCheck(for controller: AVPictureInPictureController) {
        let controllerID = ObjectIdentifier(controller)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self,
                  let current = self.pictureInPictureController,
                  ObjectIdentifier(current) == controllerID,
                  PictureInPictureReconciliationPolicy.shouldRecoverStopped(
                    localActive: self.isActive, isStarting: self.isStarting,
                    isStopping: self.isStopping,
                    systemActive: current.isPictureInPictureActive,
                    systemSuspended: current.isPictureInPictureSuspended
                  ) else { return }
            self.recordState("system PiP remained inactive after transition check")
            self.recoverUnexpectedStop()
        }
    }

    /// Keep the resume intent across superseded ActivityKit retries. We must
    /// observe the original AVKit controller stopping, rather than considering a
    /// locally discarded controller proof that iOS released its presentation.
    func prepareForLiveActivityRecovery() async -> Bool {
        startRecovery.cancel()
        if activityRecoveryResume == nil {
            activityRecoveryResume = ActivityRecoveryResume(
                shouldResume: keepsSensorSamplingActive
                    || pictureInPictureController?.isPictureInPictureActive == true
                    || resumeAfterActivityRecoveryPending,
                hidden: isVisuallyHidden || hideAfterRecoveryStart || automaticHideIntent.isPending
            )
        }
        cancelPendingAutomaticHide()
        recordState("activity recovery: releasing PiP; \(diagnosticSummary)")
        deferredStartGeneration &+= 1
        pendingStartAfterStop = false
        invalidateStartAttempt()
        invalidateStopAttempt()
        let original = pictureInPictureController
        isStarting = false
        isStopping = true
        stopBackgroundPulseDriver()
        original?.stopPictureInPicture()

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(6))
        var nextStopRequest = clock.now.advanced(by: .seconds(2))
        var inactiveChecks = 0
        while !Task.isCancelled {
            if original?.isPictureInPictureActive != true {
                inactiveChecks += 1
                if inactiveChecks >= 3 {
                    completeStopAttempt()
                    rebuildRenderingPipeline(recreateVideoCallCarrier: true)
                    attachToPendingPreviewIfNeeded()
                    recordState("activity recovery: original AVKit presentation released")
                    return true
                }
            } else {
                inactiveChecks = 0
                if clock.now >= nextStopRequest {
                    original?.stopPictureInPicture()
                    nextStopRequest = clock.now.advanced(by: .seconds(2))
                }
            }
            if clock.now >= deadline { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard !Task.isCancelled else { return false }
        isStopping = false
        isActive = original?.isPictureInPictureActive == true
        if isActive { startBackgroundPulseDriver() }
        errorMessage = "Picture in Picture could not stop. Try again."
        recordState("activity recovery: original AVKit presentation did not release")
        return false
    }

    func finishLiveActivityRecovery() {
        guard let resume = activityRecoveryResume else { return }
        activityRecoveryResume = nil
        guard resume.shouldResume else { return }
        hideAfterRecoveryStart = resume.hidden
        resumeAfterActivityRecoveryPending = true
        recordState("activity recovery: restoring PiP; hidden=\(resume.hidden)")
        if pictureInPictureController?.isPictureInPictureActive == true {
            invalidateStopAttempt()
            isStopping = false
            isActive = true
            restoreHiddenAfterRecoveryStart()
            startBackgroundPulseDriver()
        } else {
            if isStopping { completeStopAttempt() }
            isRestoringPresentation = true
            scheduleDeferredStart()
        }
    }

    private func restoreHiddenAfterRecoveryStart() {
        resumeAfterActivityRecoveryPending = false
        guard hideAfterRecoveryStart else { return }
        hideAfterRecoveryStart = false
        if contentMode == .hiddenCarrier { applyVideoCallGeometry(hidden: true) }
    }

    private func performStart(attempt: Int, repairsRemaining: Int) async {
        // Let the new carrier's layout commit even if AVKit reports possible
        // synchronously. The checks below still bound interrupted starts.
        if contentMode == .hiddenCarrier {
            try? await Task.sleep(for: .milliseconds(100))
        }
        // AVKit needs a committed, displayed source before PiP becomes possible.
        // KVO usually updates immediately; this bounded poll covers late delivery.
        let readyDeadline = ContinuousClock.now.advanced(by: startRoute.readinessTimeout)
        while ContinuousClock.now < readyDeadline {
            guard isCurrentStartAttempt(attempt) else { return }
            refreshPossibleState()
            if isPossible && sourceIsReady && UIApplication.shared.applicationState == .active { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard isCurrentStartAttempt(attempt) else { return }
        guard UIApplication.shared.applicationState == .active else {
            failStartAttempt(attempt, message: "Picture in Picture could not start.")
            return
        }
        guard let controller = pictureInPictureController,
              controller.isPictureInPicturePossible, sourceIsReady else {
            if repairsRemaining > 0 {
                await repairAndRetryStart(
                    attempt: attempt,
                    repairsRemaining: repairsRemaining - 1
                )
                return
            }
            failStartAttempt(
                attempt,
                message: "Picture in Picture is not ready. Keep the preview visible and try again."
            )
            return
        }

        startRecovery.armDeadline()
        recordState("asking AVKit to start; repairsRemaining=\(repairsRemaining) \(diagnosticSummary)")
        controller.startPictureInPicture()

        // A controller left behind by a force-quit can accept start without sending
        // either didStart or failedToStart. Give that transition a finite deadline.
        while !startRecovery.expired() {
            guard isCurrentStartAttempt(attempt) else { return }
            if controller.isPictureInPictureActive {
                completeStartAttempt(attempt)
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        guard isCurrentStartAttempt(attempt) else { return }
        if controller.isPictureInPictureActive {
            completeStartAttempt(attempt)
            return
        }
        recordState("AVKit start unconfirmed at deadline; \(diagnosticSummary)")
        guard repairsRemaining > 0, UIApplication.shared.applicationState == .active else {
            failStartAttempt(attempt, message: "Picture in Picture could not start.")
            return
        }
        await repairAndRetryStart(
            attempt: attempt,
            repairsRemaining: repairsRemaining - 1
        )
    }

    private var sourceIsReady: Bool {
        guard let sourceView, sourceView.window != nil, !sourceView.bounds.isEmpty else { return false }
        if contentMode == .hiddenCarrier {
            return videoCallSourceView?.window != nil && videoCallSourceView?.superview === sourceView
        }
        return displayLayer.superlayer === sourceView.layer
    }

    private func repairAndRetryStart(attempt: Int, repairsRemaining: Int) async {
        guard isCurrentStartAttempt(attempt) else { return }
        let previous = pictureInPictureController
        discardPictureInPictureController()
        previous?.stopPictureInPicture()
        deactivateAudioSession()
        if startRoute == .windowOnly {
            startRoute = .playbackFallback
            recordState("window-only start unavailable; trying playback compatibility once")
        }
        rebuildRenderingPipeline(recreateVideoCallCarrier: true)
        if contentMode == .liveReadings {
            renderLatest()
        }

        // Let AVKit finish releasing the previous system session before asking the
        // freshly built controller to claim PiP again.
        try? await Task.sleep(for: .milliseconds(350))
        guard isCurrentStartAttempt(attempt) else { return }
        guard UIApplication.shared.applicationState == .active else {
            failStartAttempt(attempt, message: "Picture in Picture could not start.")
            return
        }
        do {
            try prepareAudioForStart()
        } catch {
            let failure = error as NSError
            recordState("audio retry error domain=\(failure.domain) code=\(failure.code) appState=\(UIApplication.shared.applicationState)")
            failStartAttempt(attempt, message: "Picture in Picture audio mode could not start.")
            return
        }
        ensurePictureInPictureController()
        await performStart(attempt: attempt, repairsRemaining: repairsRemaining)
    }

    private func isCurrentStartAttempt(_ attempt: Int) -> Bool {
        !Task.isCancelled && isStarting && startAttempt == attempt
    }

    private func completeStartAttempt(_ attempt: Int) {
        guard startAttempt == attempt else { return }
        startRecovery.cancel()
        recordState("AVKit confirmed PiP start")
        invalidateStartAttempt()
        isStarting = false
        isActive = true
        errorMessage = nil
        let preservingRecovery = resumeAfterActivityRecoveryPending
        restoreHiddenAfterRecoveryStart()
        startBackgroundPulseDriver()
        if startRoute == .windowOnly && !preservingRecovery {
            // Reconcile the source with the request only after AVKit confirms
            // startup. A toggle changed mid-transition wins over the initial size.
            applyVideoCallGeometry(hidden: automaticallyHideOnStart)
        } else {
            scheduleAutomaticHideAfterStart(preservingRecovery: preservingRecovery)
        }
    }

    private func failStartAttempt(_ attempt: Int, message: LocalizedStringResource) {
        guard startAttempt == attempt else { return }
        if UIApplication.shared.applicationState != .active {
            startRecovery.deferInterruptedStart()
            recordState("start interrupted offscreen; foregroundRetry=\(startRecovery.retryPending)")
        }
        cancelPendingAutomaticHide()
        invalidateStartAttempt()
        let previous = pictureInPictureController
        discardPictureInPictureController()
        previous?.stopPictureInPicture()
        isStarting = false
        isActive = false
        stopBackgroundPulseDriver()
        deactivateAudioSession()
        errorMessage = message
        displayLayer.sampleBufferRenderer.flush()
        rebuildRenderingPipeline(recreateVideoCallCarrier: true)
        if contentMode == .liveReadings {
            renderLatest()
        }
        ensurePictureInPictureController()
        attachToPendingPreviewIfNeeded()
    }

    private func invalidateStartAttempt() {
        startAttempt &+= 1
        startTask?.cancel()
        startTask = nil
    }

    private func scheduleStopWatchdog(attempt: Int) {
        stopTask?.cancel()
        stopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled,
                  let self,
                  self.isStopping,
                  self.stopAttempt == attempt else { return }

            if self.pictureInPictureController?.isPictureInPictureActive != true {
                self.completeStopAttempt()
                return
            }

            // One final public stop request covers a delayed first transition.
            self.pictureInPictureController?.stopPictureInPicture()
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled,
                  self.isStopping,
                  self.stopAttempt == attempt else { return }

            if self.pictureInPictureController?.isPictureInPictureActive == true {
                self.forceResetAfterStopTimeout()
            } else {
                self.completeStopAttempt()
            }
        }
    }

    private func invalidateStopAttempt() {
        stopAttempt &+= 1
        stopTask?.cancel()
        stopTask = nil
    }

    private func completeStopAttempt() {
        cancelPendingAutomaticHide()
        let restart = pendingStartAfterStop
        pendingStartAfterStop = false
        invalidateStopAttempt()
        isStarting = false
        isStopping = false
        isActive = false
        stopBackgroundPulseDriver()
        if contentMode == .hiddenCarrier {
            applyVideoCallGeometry(hidden: false)
        }
        displayLayer.sampleBufferRenderer.flush()
        deactivateAudioSession()
        if pendingPipelineRebuild {
            pendingPipelineRebuild = false
            rebuildRenderingPipeline()
        }
        attachToPendingPreviewIfNeeded()
        refreshPossibleState()
        if restart {
            scheduleDeferredStart()
        }
    }

    /// The system still claims PiP is active after two bounded stop requests. The
    /// user explicitly asked to stop, so discard the wedged controller and build a
    /// clean source instead of leaving the app permanently unable to start again.
    private func forceResetAfterStopTimeout() {
        cancelPendingAutomaticHide()
        pendingStartAfterStop = false
        invalidateStopAttempt()
        isStarting = false
        isStopping = false
        isActive = false
        stopBackgroundPulseDriver()
        if contentMode == .hiddenCarrier {
            applyVideoCallGeometry(hidden: false)
        }
        deactivateAudioSession()
        pendingPipelineRebuild = false
        rebuildRenderingPipeline()
        if contentMode == .liveReadings {
            renderLatest()
        }
        ensurePictureInPictureController()
        attachToPendingPreviewIfNeeded()
        errorMessage = "Picture in Picture was reset after iOS did not finish stopping it. You can start it again now."
    }

    private func prepareAudioForStart() throws {
        guard startRoute.needsAudioActivation else {
            deactivateAudioSession()
            // Deactivation alone leaves the old category in place after using
            // the live meter. Discard that playback configuration on mode switch.
            let session = AVAudioSession.sharedInstance()
            if !ownsPlaybackSession, session.category == .playback {
                do {
                    try session.setCategory(.ambient, mode: .default)
                } catch {
                    recordState("audio category reset failed code=\((error as NSError).code)")
                }
            }
            recordState("window-only PiP, category=\(session.category.rawValue) playbackByApp=\(ownsPlaybackSession)")
            return
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        ownsPlaybackSession = true
    }

    private func deactivateAudioSession() {
        guard ownsPlaybackSession else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            ownsPlaybackSession = false
        } catch {
            recordState("playback release error code=\((error as NSError).code)")
        }
    }

    /// The 0.1 pt path follows the public VideoCall PiP sizing mechanism used by
    /// GlobalRefresh-PiP. It changes AVKit's content size rather than moving or
    /// covering a system-owned PiP window.
    func setVisuallyHidden(_ hidden: Bool) {
        recordState("action: hide requested=\(hidden)")
        guard contentMode == .hiddenCarrier else { return }
        cancelPendingAutomaticHide()
        guard isActive else {
            errorMessage = "Start Picture in Picture before changing its hidden state."
            return
        }
        applyVideoCallGeometry(hidden: hidden)
    }

    private func cancelPendingAutomaticHide() {
        automaticHideTask?.cancel()
        automaticHideTask = nil
        automaticHideIntent.cancel()
    }

    private func scheduleAutomaticHideAfterStart(preservingRecovery: Bool) {
        automaticHideTask?.cancel()
        automaticHideTask = nil
        guard let controller = pictureInPictureController else {
            automaticHideIntent.cancel()
            return
        }
        guard let token = automaticHideIntent.schedule(
            enabled: automaticallyHideOnStart,
            isHiddenMode: contentMode == .hiddenCarrier,
            preservingRecovery: preservingRecovery
        ) else { return }

        let controllerID = ObjectIdentifier(controller)
        recordState("automatic hide scheduled after PiP start")
        automaticHideTask = Task { @MainActor [weak self] in
            // The active-state observation can arrive before the system finishes
            // presenting its window. Give that transition a moment to settle.
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let self,
                  self.automaticHideIntent.consume(token) else { return }
            self.automaticHideTask = nil
            guard self.automaticallyHideOnStart,
                  self.contentMode == .hiddenCarrier,
                  self.isActive, !self.isStarting, !self.isStopping,
                  !self.isRepairingLiveActivity,
                  let current = self.pictureInPictureController,
                  ObjectIdentifier(current) == controllerID,
                  current.isPictureInPictureActive,
                  !self.isVisuallyHidden else {
                self.recordState("automatic hide skipped after state change")
                return
            }
            self.recordState("automatic hide: requesting 0.1 pt")
            self.applyVideoCallGeometry(hidden: true)
        }
    }

    private func ensurePictureInPictureController() {
        guard pictureInPictureController == nil, isSupported else { return }
        let controller: AVPictureInPictureController
        switch contentMode {
        case .liveReadings:
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self
            )
            controller = AVPictureInPictureController(contentSource: source)
        case .hiddenCarrier:
            configureVideoCallCarrier()
            guard let videoCallSourceView, let videoCallContentController else { return }
            let source = AVPictureInPictureController.ContentSource(
                activeVideoCallSourceView: videoCallSourceView,
                contentViewController: videoCallContentController
            )
            controller = AVPictureInPictureController(contentSource: source)
        }
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        pictureInPictureController = controller
        // `controlsStyle` is the one part of the supplied AVPlayerLayer example
        // that differs from our stable sample-buffer implementation. Apply it as
        // soon as the standard PiP controller exists; iOS remains solely
        // responsible for dragging, edge docking and the restore affordance.
        setSystemControlsHidden()
        let controllerID = ObjectIdentifier(controller)
        pictureInPicturePossibleObservation = controller.observe(
            \.isPictureInPicturePossible,
            options: [.initial, .new]
        ) { [weak self] _, change in
            let possible = change.newValue ?? false
            Task { @MainActor [weak self] in
                guard let self,
                      let current = self.pictureInPictureController,
                      ObjectIdentifier(current) == controllerID else { return }
                self.isPossible = possible
            }
        }
        pictureInPictureActiveObservation = controller.observe(
            \.isPictureInPictureActive,
            options: [.new]
        ) { [weak self] _, change in
            let active = change.newValue ?? false
            Task { @MainActor [weak self] in
                guard let self,
                      let current = self.pictureInPictureController,
                      ObjectIdentifier(current) == controllerID else { return }
                if active {
                    guard current.isPictureInPictureActive else { return }
                    if self.isStarting {
                        self.completeStartAttempt(self.startAttempt)
                    } else if !self.isStopping && !self.isActive {
                        self.recordState("adopted active system PiP from observation")
                        self.isActive = true
                        self.errorMessage = nil
                        self.restoreHiddenAfterRecoveryStart()
                        self.startBackgroundPulseDriver()
                    }
                } else if self.isStopping {
                    if !current.isPictureInPictureActive && !current.isPictureInPictureSuspended {
                        self.completeStopAttempt()
                    }
                } else if self.isActive {
                    self.scheduleUnexpectedStopCheck(for: current)
                }
            }
        }
        pictureInPictureSuspendedObservation = controller.observe(
            \.isPictureInPictureSuspended,
            options: [.new]
        ) { [weak self] _, change in
            let suspended = change.newValue ?? false
            Task { @MainActor [weak self] in
                guard let self,
                      let current = self.pictureInPictureController,
                      ObjectIdentifier(current) == controllerID,
                      current.isPictureInPictureSuspended == suspended else { return }
                self.recordState("system suspended=\(suspended) active=\(current.isPictureInPictureActive)")
                guard suspended, self.automaticallyHideOnStart,
                      self.contentMode == .hiddenCarrier,
                      self.isActive,
                      !self.isVisuallyHidden else { return }
                self.applyVideoCallGeometry(hidden: true)
            }
        }
    }

    private func rebuildRenderingPipeline(recreateVideoCallCarrier: Bool = false) {
        discardPictureInPictureController()

        displayLayer.removeFromSuperlayer()
        videoCallSourceView?.removeFromSuperview()

        switch contentMode {
        case .liveReadings:
            tearDownVideoCallCarrier()
            let replacement = AVSampleBufferDisplayLayer()
            configure(replacement)
            displayLayer = replacement
            playbackTimebase = nil
            pixelBufferPool = nil
            videoFormatDescription = nil
            configurePlaybackTimebase()
        case .hiddenCarrier:
            if recreateVideoCallCarrier {
                tearDownVideoCallCarrier()
            }
            configureVideoCallCarrier()
        }

        if let sourceView {
            attachActiveSurface(to: sourceView)
            layoutActiveSurface(in: sourceView.bounds)
        }
    }

    private func discardPictureInPictureController() {
        cancelPendingAutomaticHide()
        pictureInPicturePossibleObservation = nil
        pictureInPictureActiveObservation = nil
        pictureInPictureSuspendedObservation = nil
        pictureInPictureController?.delegate = nil
        pictureInPictureController = nil
        isPossible = false
    }

    private func configureVideoCallCarrier() {
        guard videoCallContentController == nil else { return }

        let contentController = AVPictureInPictureVideoCallViewController()
        contentController.preferredContentSize = Self.visibleVideoCallSize
        contentController.view.backgroundColor = .clear
        contentController.view.isOpaque = false
        contentController.view.clipsToBounds = true

        let contentView = UIView()
        contentView.translatesAutoresizingMaskIntoConstraints = false
        contentView.backgroundColor = .clear
        contentView.isOpaque = false
        contentController.view.addSubview(contentView)
        NSLayoutConstraint.activate([
            contentView.leadingAnchor.constraint(equalTo: contentController.view.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: contentController.view.trailingAnchor),
            contentView.topAnchor.constraint(equalTo: contentController.view.topAnchor),
            contentView.bottomAnchor.constraint(equalTo: contentController.view.bottomAnchor)
        ])

        let source = UIView(frame: CGRect(origin: .zero, size: Self.visibleVideoCallSize))
        source.backgroundColor = .clear
        source.isOpaque = false
        source.clipsToBounds = true

        videoCallContentController = contentController
        videoCallContentView = contentView
        videoCallSourceView = source
        isVisuallyHidden = false
    }

    private func tearDownVideoCallCarrier() {
        videoCallSourceView?.removeFromSuperview()
        videoCallContentView?.removeFromSuperview()
        videoCallSourceView = nil
        videoCallContentView = nil
        videoCallContentController = nil
        isVisuallyHidden = false
    }

    private func attachActiveSurface(to view: UIView) {
        switch contentMode {
        case .liveReadings:
            view.layer.addSublayer(displayLayer)
        case .hiddenCarrier:
            configureVideoCallCarrier()
            if let videoCallSourceView {
                view.addSubview(videoCallSourceView)
            }
        }
    }

    private func layoutActiveSurface(in bounds: CGRect) {
        displayLayer.frame = bounds
        guard contentMode == .hiddenCarrier, let videoCallSourceView else { return }
        let targetSize = isVisuallyHidden
            ? Self.hiddenVideoCallSize
            : Self.visibleVideoCallSize
        videoCallSourceView.frame = CGRect(
            x: bounds.midX - targetSize.width / 2,
            y: bounds.midY - targetSize.height / 2,
            width: targetSize.width,
            height: targetSize.height
        )
    }

    private func applyVideoCallGeometry(hidden: Bool) {
        guard let videoCallContentController else { return }
        let size = hidden ? Self.hiddenVideoCallSize : Self.visibleVideoCallSize
        isVisuallyHidden = hidden
        UIView.performWithoutAnimation {
            videoCallContentController.preferredContentSize = size
            if hidden {
                videoCallContentController.view.alpha = 0.01
                videoCallContentView?.alpha = 0.01
            } else {
                videoCallContentController.view.alpha = 1
                videoCallContentView?.alpha = 1
            }
            if let sourceView {
                layoutActiveSurface(in: sourceView.bounds)
                sourceView.layoutIfNeeded()
            }
            videoCallContentController.view.layoutIfNeeded()
        }
    }

    private func startBackgroundPulseDriver() {
        guard contentMode == .hiddenCarrier, backgroundPulseDisplayLink == nil else { return }
        let displayLink = CADisplayLink(
            target: self,
            selector: #selector(handleBackgroundPulse(_:))
        )
        displayLink.preferredFramesPerSecond = 1
        displayLink.add(to: .main, forMode: .common)
        backgroundPulseDisplayLink = displayLink
        lastBackgroundPulseTimestamp = 0
    }

    private func stopBackgroundPulseDriver() {
        backgroundPulseDisplayLink?.invalidate()
        backgroundPulseDisplayLink = nil
        lastBackgroundPulseTimestamp = 0
    }

    @objc private func handleBackgroundPulse(_ displayLink: CADisplayLink) {
        guard contentMode == .hiddenCarrier,
              isActive,
              UIApplication.shared.applicationState == .background else { return }
        guard lastBackgroundPulseTimestamp == 0
                || displayLink.timestamp - lastBackgroundPulseTimestamp >= 0.8 else { return }
        lastBackgroundPulseTimestamp = displayLink.timestamp

        // Keep the system-hosted 0.1 pt surface participating in compositing. The
        // alpha difference is below visibility, but avoids a permanently unchanged
        // transparent layer being collapsed into a low-frequency background path.
        hiddenPulsePhase.toggle()
        videoCallContentView?.layer.backgroundColor = UIColor.black
            .withAlphaComponent(hiddenPulsePhase ? 0.001 : 0.002)
            .cgColor
        backgroundPulse?()
    }

    private func attachToPendingPreviewIfNeeded() {
        guard !keepsSensorSamplingActive else { return }
        if let pendingSourceView, sourceView !== pendingSourceView {
            self.pendingSourceView = nil
            sourceView = pendingSourceView
            sourceViewWasDismantled = false
            displayLayer.removeFromSuperlayer()
            videoCallSourceView?.removeFromSuperview()
            attachActiveSurface(to: pendingSourceView)
            layoutActiveSurface(in: pendingSourceView.bounds)
            if contentMode == .liveReadings {
                renderLatest()
            }
        } else if sourceViewWasDismantled {
            self.pendingSourceView = nil
            sourceViewWasDismantled = false
            displayLayer.removeFromSuperlayer()
            videoCallSourceView?.removeFromSuperview()
            sourceView = nil
            isPossible = false
        }
    }

    private func setSystemControlsHidden() {
        guard let pictureInPictureController else { return }
        let selector = NSSelectorFromString("setControlsStyle:")
        guard pictureInPictureController.responds(to: selector) else { return }
        pictureInPictureController.setValue(2, forKey: "controlsStyle")
    }

    private func configure(_ layer: AVSampleBufferDisplayLayer) {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        layer.preventsDisplaySleepDuringVideoPlayback = false
    }

    private func configurePlaybackTimebase() {
        guard playbackTimebase == nil else { return }
        let clock = CMClockGetHostTimeClock()
        var optionalTimebase: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: clock,
            timebaseOut: &optionalTimebase
        ) == noErr, let timebase = optionalTimebase else { return }

        let now = CMClockGetTime(clock)
        guard CMTimebaseSetTime(timebase, time: now) == noErr,
              CMTimebaseSetRate(timebase, rate: 1) == noErr else { return }
        playbackTimebase = timebase
        displayLayer.controlTimebase = timebase
    }

    private func refreshPossibleState() {
        isPossible = pictureInPictureController?.isPictureInPicturePossible ?? false
    }

    private func renderLatest() {
        guard shouldRenderVideoFrames else { return }
        let content = TelemetryVideoFrameView(
            data: latestData,
            showPower: showPower,
            showTemperatures: showTemperatures,
            layout: layout,
            temperatureSelection: temperatureSelection
        )
        .frame(width: Self.frameSize.width, height: Self.frameSize.height)
        .environment(\.colorScheme, .dark)
        .environment(\.locale, .current)

        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        renderer.isOpaque = true
        guard let image = renderer.cgImage,
              let sampleBuffer = makeSampleBuffer(from: image, size: Self.frameSize) else { return }

        // The renderer API is the iOS 17 replacement for enqueuing directly on the
        // display layer. Each buffer is marked for immediate display, so a fresh
        // telemetry frame replaces the previous one instead of building a queue.
        let videoRenderer = displayLayer.sampleBufferRenderer
        if videoRenderer.status == .failed {
            // Once AVFoundation loses decoder resources it rejects every later
            // frame until flushed. Recover on the next one-second telemetry tick
            // instead of leaving a permanent black window until process restart.
            videoRenderer.flush()
        }
        videoRenderer.enqueue(sampleBuffer)
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.refreshPossibleState()
        }
    }

    private func makeSampleBuffer(from image: CGImage, size: CGSize) -> CMSampleBuffer? {
        let width = Int(size.width)
        let height = Int(size.height)
        if pixelBufferPool == nil {
            let poolAttributes: [CFString: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey: 3
            ]
            let pixelAttributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ]
            var optionalPool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                poolAttributes as CFDictionary,
                pixelAttributes as CFDictionary,
                &optionalPool
            ) == kCVReturnSuccess,
                  let optionalPool else { return nil }
            pixelBufferPool = optionalPool
        }

        guard let pixelBufferPool else { return nil }
        var optionalPixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault,
            pixelBufferPool,
            &optionalPixelBuffer
        ) == kCVReturnSuccess,
              let pixelBuffer = optionalPixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(
                data: baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.premultipliedFirst.rawValue
              ) else { return nil }

        // ImageRenderer's CGImage is already in the bitmap context's row order.
        // Applying an additional UIKit-style Y flip here turns the entire monitor
        // upside down in both the inline preview and the PiP window.
        context.draw(image, in: CGRect(origin: .zero, size: size))

        let format: CMVideoFormatDescription
        if let videoFormatDescription {
            format = videoFormatDescription
        } else {
            var optionalFormat: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &optionalFormat
            ) == noErr, let optionalFormat else { return nil }
            videoFormatDescription = optionalFormat
            format = optionalFormat
        }

        let timestamp = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 1),
                                        presentationTimeStamp: timestamp,
                                        decodeTimeStamp: .invalid)
        var optionalSampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &optionalSampleBuffer
        ) == noErr, let sampleBuffer = optionalSampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true
        ) {
            let dictionary = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0),
                to: CFMutableDictionary.self
            )
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sampleBuffer
    }

}

extension TelemetryPictureInPictureController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        guard self.pictureInPictureController === pictureInPictureController else { return }
        // `willStart` is not a terminal result. Keep the watchdog alive until AVKit
        // confirms didStart; otherwise a half-finished transition can look active
        // internally while no system PiP window was actually created.
        recordState("AVKit willStart")
        errorMessage = nil
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        guard self.pictureInPictureController === pictureInPictureController else { return }
        if isStopping {
            // The start callback crossed the user's stop request. Preserve the
            // user's intent and leave the stop watchdog armed.
            pictureInPictureController.stopPictureInPicture()
        } else if isStarting {
            completeStartAttempt(startAttempt)
        } else {
            isActive = true
            errorMessage = nil
            restoreHiddenAfterRecoveryStart()
            startBackgroundPulseDriver()
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        guard self.pictureInPictureController === pictureInPictureController else { return }
        let failure = error as NSError
        recordState("AVKit start failure domain=\(failure.domain) code=\(failure.code)")
        if isStopping {
            completeStopAttempt()
        } else if isStarting, startRoute == .windowOnly,
                  UIApplication.shared.applicationState == .active {
            // An explicit AVKit rejection can arrive synchronously from start().
            // Retire that attempt before scheduling the single fallback.
            invalidateStartAttempt()
            discardPictureInPictureController()
            let attempt = startAttempt
            startTask = Task { @MainActor [weak self] in
                await self?.repairAndRetryStart(attempt: attempt, repairsRemaining: 0)
            }
        } else if isStarting {
            failStartAttempt(startAttempt, message: "Picture in Picture could not start.")
        } else {
            cancelPendingAutomaticHide()
            isActive = false
            stopBackgroundPulseDriver()
            deactivateAudioSession()
            errorMessage = "Picture in Picture could not start."
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        guard self.pictureInPictureController === pictureInPictureController else { return }
        invalidateStartAttempt()
        if isStopping {
            completeStopAttempt()
        } else if isActive {
            recoverUnexpectedStop()
        } else {
            completeStopAttempt()
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }
}

extension TelemetryPictureInPictureController: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        // Telemetry is a live source with no meaningful paused or seekable state.
        pictureInPictureController.invalidatePlaybackState()
    }

    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping @Sendable () -> Void
    ) {
        completionHandler()
    }

    func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        // The telemetry stream and its media session must remain eligible while
        // PiP is active; otherwise the visible PiP can survive while its sensor
        // values and the Dynamic Island stop advancing in the background.
        false
    }
}
