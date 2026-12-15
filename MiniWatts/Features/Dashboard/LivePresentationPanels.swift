import SwiftUI
import UIKit

/// Keep daily actions visible; configuration and technical evidence are opt-in.
/// RootView retains the AVKit source independently of these disclosures.
struct LiveActivityControlPanel: View {
    @AppStorage("prioritizeIslandDuringPiP") private var prioritizeIslandDuringPiP = true
    @Environment(PowerMonitor.self) private var monitor
    @Environment(TelemetryPictureInPictureController.self) private var pictureInPicture
    @Environment(\.openURL) private var openURL
    @State private var showingProblemReport = false
    @State private var showingOptions = false

    var body: some View {
        @Bindable var monitor = monitor
        Panel("Live Activity", systemImage: "platter.filled.top.iphone") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Enable Live Activity", isOn: $monitor.liveActivityEnabled)
                    .tint(.mwAccent)
                    .disabled(!monitor.liveActivitiesAvailable && !monitor.liveActivityEnabled)
                status

                if !monitor.liveActivitiesAvailable {
                    Button("Open iOS Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .buttonStyle(.bordered)
                } else if monitor.liveActivityEnabled {
                    Button { monitor.restoreDynamicIsland() } label: {
                        Label(recoveryActionTitle, systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.bordered)
                    .tint(.mwAccent)
                    .accessibilityHint("Request a new Live Activity when its Dynamic Island display is missing.")
                }

                DisclosureGroup("Display options", isExpanded: $showingOptions) {
                    if showingOptions { options.padding(.top, 8) }
                }
                .font(.subheadline)
                .tint(.mwAccent)

                Text("Background refresh needs the floating monitor. A Live Activity alone cannot keep sensor sampling active.")
                    .font(.caption)
                    .foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)

                DisclosureGroup("Help and recovery details") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Choose the compact Dynamic Island's left and right contents independently. For example, use status icon + power, or power + temperature. The right-side choice is also the primary readout when expanded.")
                        Text("When activities share the Dynamic Island or iOS limits its width, MiniWatts shows the multiple-activity choice alone. iOS decides its position; left and right choices apply when there is enough space.")
                        Text("Upload and download speeds count traffic from the whole device over the latest sample, including other apps. The first sample, a network change, or a long pause shows no reading until two adjacent samples are available. K and M mean KB/s and MB/s in the compact island.")
                        Text("Widgets read the sensors themselves whenever iOS refreshes them — usually every 15 to 60 minutes — and straight away when you plug in or unplug with MiniWatts open. Each one says when its numbers were taken.")
                        Text(verbatim: monitor.liveActivityRecoveryDetail)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        if monitor.liveActivityEnabled && monitor.liveActivitiesAvailable {
                            Button("Restart Live Activity and floating monitor") {
                                monitor.restartLiveActivityWithPictureInPicture()
                            }
                            .disabled(monitor.liveActivityRecoveryStatus == .restarting)
                        }
                        reportButton
                    }
                    .font(.caption)
                    .foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                }
                .font(.caption)
                if case .failed = monitor.liveActivityRecoveryStatus { reportButton }
            }
        }
        .sheet(isPresented: $showingProblemReport) { ProblemReportView() }
    }

    private var recoveryActionTitle: LocalizedStringKey {
        monitor.liveActivityRecoveryStatus == .restarting ? "Retry recovery" : "Restore Dynamic Island"
    }

    @ViewBuilder private var status: some View {
        if !monitor.liveActivitiesAvailable {
            PresentationStatusRow(title: "Live Activities are disabled in iOS Settings.",
                                  symbol: "exclamationmark.circle", tint: .mwLoss)
        } else if !monitor.liveActivityEnabled {
            PresentationStatusRow(title: "Live Activity is off", symbol: "pause.circle", tint: .mwMuted)
        } else {
            switch monitor.liveActivityRecoveryStatus {
            case .idle:
                PresentationStatusRow(title: "Waiting for iOS", symbol: "clock", tint: .mwLoss)
            case .restarting:
                PresentationStatusRow(title: "Recovering Live Activity", symbol: "arrow.clockwise", tint: .mwAccent,
                                      detail: "Keep MiniWatts open while iOS starts the replacement.")
            case .running:
                if pictureInPicture.isStarting {
                    PresentationStatusRow(title: "Waiting for background refresh", symbol: "hourglass", tint: .mwLoss,
                                          detail: "Keep MiniWatts open until iOS confirms that Picture in Picture has started.")
                } else if !pictureInPicture.isActive && pictureInPicture.errorMessage != nil {
                    PresentationStatusRow(title: "Live Activity is updating in the foreground only",
                                          symbol: "exclamationmark.triangle", tint: .mwLoss,
                                          detail: "Restart the floating monitor below to resume background readings.")
                } else {
                    PresentationStatusRow(title: "Live Activity is active", symbol: "checkmark.circle", tint: .mwBattery,
                                          detail: "iOS controls island visibility. If it is missing, restart here even if the Lock Screen card is still visible.")
                }
            case .failed:
                PresentationStatusRow(title: "Live Activity needs attention", symbol: "exclamationmark.triangle", tint: .mwDanger,
                                      detail: "Keep MiniWatts open and retry. If recovery fails again, export a problem report below.")
            }
        }
    }

    private var reportButton: some View {
        Button { showingProblemReport = true } label: {
            Label("Share recovery diagnostics", systemImage: "square.and.arrow.up")
                .frame(minHeight: 44)
        }
        .tint(.mwAccent)
    }

    private var options: some View {
        @Bindable var monitor = monitor
        return VStack(alignment: .leading, spacing: 8) {
            Text("Changing these options restarts the Live Activity automatically while the floating monitor keeps running. If you leave first, the restart waits until you return.")
                .font(.caption).foregroundStyle(Color.mwMuted)
                .fixedSize(horizontal: false, vertical: true)
            PresentationPickerRow("Left side") {
                Picker("Left side", selection: $monitor.liveActivityLeadingItem) {
                    ForEach(LiveActivityLeadingItem.allCases.filter { $0.metric.map(isAvailable) ?? true }) { item in
                        Text(item.title).tag(item)
                    }
                }
            }
            PresentationPickerRow("Right side") {
                Picker("Right side", selection: $monitor.liveActivityMetric) {
                    ForEach(LiveActivityMetric.allCases.filter(isAvailable)) { metric in
                        Text(metric.title).tag(metric)
                    }
                }
            }
            PresentationPickerRow("Multiple activities") {
                Picker("Multiple activities", selection: $monitor.liveActivityMinimalSelection) {
                    ForEach(LiveActivityMinimalSelection.allCases.filter {
                        $0 == .followRightSide || isAvailable($0.resolvedMetric(primary: monitor.liveActivityMetric))
                    }) { selection in
                        Text(selection.title).tag(selection)
                    }
                }
            }
            DisclosureGroup("Dynamic Island color levels") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Temperature colors follow iOS system thermal state: green for nominal or fair, yellow for serious, red for critical. These are not temperature limits; a hot component can still appear green if iOS reports normal.")
                    Text("Power: green below 15 W, yellow from 15 to below 30 W, red from 30 W. Both adapter and battery-side readings use the same bands.")
                    Text("Upload and download: green below 1 MB/s, yellow from 1 to below 10 MB/s, red from 10 MB/s. Power and network colors show magnitude, not a fault or safety warning.")
                    Text("Unavailable or paused data is gray. Colors update with the sampled reading and may stop updating in the background.")
                }
                .font(.caption).foregroundStyle(Color.mwMuted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
            }
            Toggle("Show temperature trends", isOn: $monitor.liveActivityShowsTemperatureTrend)
                .tint(.mwAccent)
            Text("Sample age counts from the last received sensor sample, not from the last screen update. Connected duration starts when the app observes a connection; unobserved gaps may conceal a disconnection. It does not mean charging was continuous. If the connection is unknown or the reading is stale, its duration is unavailable.")
                .font(.caption).foregroundStyle(Color.mwMuted)
                .fixedSize(horizontal: false, vertical: true)
            Text("Battery peak is the highest reading observed since this app run began, while connected or unplugged. It resets when the app restarts and can miss peaks during sampling gaps. Change rates use at least one minute of continuous readings; the numeric rate remains available when trend arrows are off.")
                .font(.caption).foregroundStyle(Color.mwMuted)
                .fixedSize(horizontal: false, vertical: true)
            Text("Trends need at least one minute of continuous readings from the same source. Arrows show warming, cooling or stable; expand the island for °C/min. This is a sensor trend, not a temperature accuracy check.")
                .font(.caption).foregroundStyle(Color.mwMuted)
                .fixedSize(horizontal: false, vertical: true)
            Text("Charge gained is the net increase in system battery percentage since this observed charge began, not Wh converted to percent. For example, 53% to 61% shows +8%. Consumption offsets the increase; below the starting level shows +0%. Unknown readings show a dash. Unplugging ends the session.")
                .font(.caption).foregroundStyle(Color.mwMuted)
                .fixedSize(horizontal: false, vertical: true)
            Text("Power into battery is separate from adapter input and is unavailable when unplugged or the charging rail cannot be read. Thermal pressure is iOS's assessment, not a temperature or a measured CPU clock. Extra component options appear only when a sensor is available; saved choices stay selectable if a reading temporarily disappears.")
                .font(.caption).foregroundStyle(Color.mwMuted)
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("Advanced priority setting") {
                Toggle("Prioritize the island during Picture in Picture", isOn: $prioritizeIslandDuringPiP)
                Text("While Picture in Picture runs, use score 1 and request a new activity once in the foreground. Your saved score returns when the window closes. iOS decides visibility.")
                    .font(.caption).foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
                PresentationPickerRow("Relevance score (experimental)") {
                    Picker("Relevance score (experimental)", selection: $monitor.liveActivityRelevanceScore) {
                        Text("1 · Current default").tag(1)
                        Text("0 · Lower relevance").tag(0)
                    }
                    .accessibilityHint("The Live Activity restarts to apply the change. iOS decides the final position.")
                }
                Text("MiniWatts applies the new score when the Live Activity restarts. Apple documents this score for ranking multiple activities from the same app; it does not guarantee a change in position next to other apps. When MiniWatts is alone, its display stays the same.")
                    .font(.caption).foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func isAvailable(_ metric: LiveActivityMetric) -> Bool {
        // Never silently replace a saved selection when a private sensor drops out.
        if monitor.liveActivityMetric == metric || monitor.liveActivityLeadingItem.metric == metric
            || monitor.liveActivityMinimalSelection.resolvedMetric(primary: monitor.liveActivityMetric) == metric {
            return true
        }
        switch metric {
        case .chargerTemperature, .chargerTemperatureRate: return monitor.snapshot.chargerTemperature != nil
        case .wirelessCoilTemperature, .wirelessCoilTemperatureRate: return monitor.snapshot.temperature(in: .wirelessCoil) != nil
        default: return true
        }
    }
}

struct FloatingMonitorControlPanel: View {
    @Environment(TelemetryPictureInPictureController.self) private var pictureInPicture
    @State private var showingOptions = false
    @State private var showingProblemReport = false

    var body: some View {
        Panel("Floating monitor", systemImage: "pip") {
            VStack(alignment: .leading, spacing: 12) {
                status
                Button {
                    if pictureInPicture.isActive || pictureInPicture.isStarting { pictureInPicture.stop() }
                    else { pictureInPicture.start() }
                } label: {
                    Label(primaryActionTitle, systemImage: pictureInPicture.isActive || pictureInPicture.isStarting ? "pip.exit" : "pip.enter")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .tint(.mwAccent)
                .disabled(pictureInPicture.isStopping || pictureInPicture.isRepairingLiveActivity
                          || !pictureInPicture.isSupported
                          || (!pictureInPicture.isActive && !pictureInPicture.isStarting && !pictureInPicture.hasSelectedContent))

                if pictureInPicture.contentMode == .hiddenCarrier {
                    Toggle("Hide automatically after opening", isOn: Binding(
                        get: { pictureInPicture.automaticallyHideOnStart },
                        set: { pictureInPicture.automaticallyHideOnStart = $0 }
                    ))
                    .font(.subheadline)
                    .tint(.mwAccent)
                }

                if pictureInPicture.contentMode == .hiddenCarrier, pictureInPicture.isActive,
                   !pictureInPicture.isRepairingLiveActivity && !pictureInPicture.isStopping {
                    Button { pictureInPicture.setVisuallyHidden(!pictureInPicture.isVisuallyHidden) } label: {
                        Label(visibilityActionTitle,
                              systemImage: pictureInPicture.isVisuallyHidden ? "rectangle.inset.filled" : "rectangle.compress.vertical")
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.bordered)
                }

                if let errorMessage = pictureInPicture.errorMessage {
                    EmptyNote(text: errorMessage, systemImage: "exclamationmark.circle")
                    recoveryActions
                }
                if !pictureInPicture.hasSelectedContent {
                    EmptyNote(text: "Select at least one item to display.", systemImage: "exclamationmark.circle")
                }

                DisclosureGroup("Content and preview", isExpanded: $showingOptions) {
                    if showingOptions { options.padding(.top, 8) }
                }
                .font(.subheadline)
                .tint(.mwAccent)
                Text(modeDescription)
                    .font(.caption).foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
                DisclosureGroup("Help and recovery details") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("The floating monitor redraws once per second. Choose all temperatures or one component; the iOS system thermal state is always shown. Together shows power and temperatures at the same time; Separate pages alternates between them every four seconds.")
                        Text(parkingHelp)
                        Text(verbatim: pictureInPicture.diagnosticSummary)
                            .font(.caption.monospaced()).textSelection(.enabled)
                        recoveryActions
                    }
                    .font(.caption).foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                }
                .font(.caption)
            }
        }
        .sheet(isPresented: $showingProblemReport) { ProblemReportView() }
    }

    private var primaryActionTitle: LocalizedStringKey {
        if pictureInPicture.isRepairingLiveActivity { return "Recovering Live Activity" }
        if pictureInPicture.isStopping { return "Stopping Picture in Picture" }
        if pictureInPicture.isStarting { return "Cancel start" }
        return pictureInPicture.isActive ? "Stop Picture in Picture" : "Start Picture in Picture"
    }

    private var visibilityActionTitle: LocalizedStringKey {
        pictureInPicture.isVisuallyHidden ? "Restore floating window" : "Hide floating window to 0.1 pt"
    }

    private var modeDescription: LocalizedStringResource {
        if pictureInPicture.contentMode == .liveReadings {
            return "Leave MiniWatts after the floating window opens. Close it to stop background sampling."
        }
        if pictureInPicture.automaticallyHideOnStart {
            return "After Picture in Picture starts, MiniWatts requests hiding to 0.1 pt. The session stays active; use Restore or Stop here."
        }
        return "Hidden mode keeps the floating session running. Use Restore or Stop here when you need it."
    }

    private var parkingHelp: LocalizedStringResource {
        if pictureInPicture.contentMode == .liveReadings {
            return "Stop Picture in Picture before changing modes. Swipe the floating monitor to either screen edge when you want to park it."
        }
        if pictureInPicture.automaticallyHideOnStart {
            return "Automatic hiding is requested after the window starts. If it remains visible, use Restore and then Hide here. iOS controls the actual presentation."
        }
        return "Start Picture in Picture, then swipe it to either screen edge. MiniWatts hides it automatically when iOS reports that it is parked; if iOS does not report that state, return here and tap Hide floating window to 0.1 pt. Open MiniWatts again to restore or stop it."
    }

    @ViewBuilder private var status: some View {
        if !pictureInPicture.isSupported {
            PresentationStatusRow(title: "Picture in Picture is not supported on this device.", symbol: "exclamationmark.circle", tint: .mwLoss)
        } else if pictureInPicture.isRepairingLiveActivity {
            PresentationStatusRow(title: "Floating monitor temporarily paused", symbol: "arrow.clockwise", tint: .mwAccent,
                                  detail: "Live Activity recovery is in progress. The previous floating-window state will be restored automatically.")
        } else if pictureInPicture.isStopping {
            PresentationStatusRow(title: "Stopping Picture in Picture", symbol: "hourglass", tint: .mwAccent)
        } else if pictureInPicture.isStarting {
            PresentationStatusRow(title: "Opening floating monitor", symbol: "hourglass", tint: .mwAccent,
                                  detail: "Wait for the window to appear before leaving MiniWatts. You can cancel this attempt below.")
        } else if pictureInPicture.isActive {
            PresentationStatusRow(title: pictureInPicture.isVisuallyHidden ? "Hide requested; floating monitor is running" : "Floating monitor is running",
                                  symbol: pictureInPicture.isVisuallyHidden ? "eye.slash" : "pip", tint: .mwBattery)
        } else {
            PresentationStatusRow(title: pictureInPicture.errorMessage == nil ? "Floating monitor is off" : "Floating monitor needs attention",
                                  symbol: pictureInPicture.errorMessage == nil ? "pip" : "exclamationmark.triangle",
                                  tint: pictureInPicture.errorMessage == nil ? .mwMuted : .mwDanger)
        }
    }

    private var recoveryActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { pictureInPicture.resetAndRestart() } label: {
                Label("Reset and reopen floating monitor", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.bordered)
            .disabled(!pictureInPicture.isSupported || !pictureInPicture.hasSelectedContent || pictureInPicture.isRepairingLiveActivity)
            Button { showingProblemReport = true } label: {
                Label("Share recovery diagnostics", systemImage: "square.and.arrow.up")
                    .frame(minHeight: 44)
            }
        }
        .tint(.mwAccent)
    }

    private var options: some View {
        @Bindable var pictureInPicture = pictureInPicture
        return VStack(alignment: .leading, spacing: 12) {
            Toggle("Show live readings in the floating window", isOn: Binding(
                get: { pictureInPicture.contentMode == .liveReadings },
                set: { pictureInPicture.contentMode = $0 ? .liveReadings : .hiddenCarrier }
            ))
            .tint(.mwAccent)
            .disabled(pictureInPicture.keepsSensorSamplingActive || pictureInPicture.isRepairingLiveActivity)
            if pictureInPicture.keepsSensorSamplingActive || pictureInPicture.isRepairingLiveActivity {
                Text("Stop the floating monitor before changing its mode.")
                    .font(.caption).foregroundStyle(Color.mwMuted)
            }
            if pictureInPicture.contentMode == .liveReadings {
                Toggle("Charging power", isOn: $pictureInPicture.showPower).tint(.mwAccent)
                Toggle("Component temperatures", isOn: $pictureInPicture.showTemperatures).tint(.mwAccent)
                if pictureInPicture.showTemperatures {
                    PresentationPickerRow("Temperature display") {
                        Picker("Temperature display", selection: $pictureInPicture.temperatureSelection) {
                            Text("All components").tag(TelemetryTemperatureSelection.all)
                            Text("SoC temperature").tag(TelemetryTemperatureSelection.soc)
                            Text("Battery temperature").tag(TelemetryTemperatureSelection.battery)
                            Text("Charger temperature").tag(TelemetryTemperatureSelection.charger)
                            Text("Hottest component").tag(TelemetryTemperatureSelection.hottest)
                        }
                    }
                }
                if pictureInPicture.showPower && pictureInPicture.showTemperatures {
                    PresentationPickerRow("Layout") {
                        Picker("Layout", selection: $pictureInPicture.layout) {
                            Text("Together").tag(TelemetryPictureInPictureLayout.together)
                            Text("Separate pages").tag(TelemetryPictureInPictureLayout.separatePages)
                        }
                    }
                }
            }
            TelemetryPictureInPictureInlinePreview(controller: pictureInPicture)
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityLabel("Picture in Picture preview")
        }
    }
}
