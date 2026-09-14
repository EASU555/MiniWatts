import AVFoundation
import Observation

/// Keeps local sensor sampling eligible for background execution while the user-
/// controlled Live Activity is active. The extension cannot continuously poll PMU
/// sensors itself, and this sideload-focused project has no APNs server.
@Observable
final class LiveActivityBackgroundRefreshKeeper {
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var player: AVAudioPlayerNode?
    @ObservationIgnored private var silence: AVAudioPCMBuffer?
    @ObservationIgnored private var shouldRun = false
    @ObservationIgnored private var needsRebuild = true
    @ObservationIgnored private var observationTasks: [Task<Void, Never>] = []

    private(set) var isRunning = false

    init() {
        rebuildAudioGraph()
        observeAudioLifecycle()
    }

    deinit {
        observationTasks.forEach { $0.cancel() }
    }

    /// Calling this on every sensor tick doubles as a health check after route and
    /// audio-session changes.
    @discardableResult
    func setActive(_ shouldRun: Bool) -> Bool {
        self.shouldRun = shouldRun
        guard shouldRun else {
            stopAudioGraph()
            return false
        }

        if needsRebuild || engine == nil || player == nil || silence == nil {
            rebuildAudioGraph()
        }
        guard let engine, let player, let silence else {
            isRunning = false
            return false
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            if !engine.isRunning { try engine.start() }
            if !player.isPlaying {
                player.scheduleBuffer(silence, at: nil, options: [.loops])
                player.play()
            }
            isRunning = engine.isRunning && player.isPlaying
            needsRebuild = !isRunning
        } catch {
            stopAudioGraph(markForRebuild: true)
        }
        return isRunning
    }

    private func rebuildAudioGraph() {
        stopAudioGraph()

        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: 44_100,
            channels: 1
        ), let newSilence = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: 44_100
        ) else {
            engine = nil
            player = nil
            silence = nil
            needsRebuild = true
            return
        }

        newSilence.frameLength = newSilence.frameCapacity
        if let samples = newSilence.floatChannelData?[0] {
            samples.initialize(repeating: 0, count: Int(newSilence.frameLength))
        }
        newEngine.attach(newPlayer)
        newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: format)
        newPlayer.volume = 0
        newEngine.prepare()

        engine = newEngine
        player = newPlayer
        silence = newSilence
        needsRebuild = false
    }

    private func stopAudioGraph(markForRebuild: Bool = false) {
        player?.stop()
        engine?.stop()
        isRunning = false
        needsRebuild = markForRebuild
    }

    private func observeAudioLifecycle() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observationTasks.append(Task { @MainActor [weak self] in
            for await notification in center.notifications(
                named: AVAudioSession.interruptionNotification,
                object: session
            ) {
                guard !Task.isCancelled else { return }
                self?.handleAudioInterruption(notification)
            }
        })
        observationTasks.append(Task { @MainActor [weak self] in
            for await _ in center.notifications(
                named: AVAudioSession.mediaServicesWereResetNotification,
                object: session
            ) {
                guard !Task.isCancelled else { return }
                self?.handleMediaServicesReset()
            }
        })
        observationTasks.append(Task { @MainActor [weak self] in
            for await notification in center.notifications(
                named: .AVAudioEngineConfigurationChange
            ) {
                guard !Task.isCancelled else { return }
                self?.handleEngineConfigurationChange(notification)
            }
        })
    }

    private func handleAudioInterruption(_ notification: Notification) {
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }

        switch type {
        case .began:
            stopAudioGraph(markForRebuild: true)
        case .ended:
            if shouldRun { setActive(true) }
        @unknown default:
            break
        }
    }

    private func handleMediaServicesReset() {
        rebuildAudioGraph()
        if shouldRun { setActive(true) }
    }

    private func handleEngineConfigurationChange(_ notification: Notification) {
        guard shouldRun,
              let changedEngine = notification.object as? AVAudioEngine,
              changedEngine === engine else { return }
        stopAudioGraph(markForRebuild: true)
        setActive(true)
    }
}
