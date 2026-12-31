import SwiftUI

struct DashboardView: View {
    @Environment(PowerMonitor.self) private var monitor
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showingSettings = false
    @State private var showingProblemReport = false
    @State private var scrollProbe = DashboardScrollProbe()

    private static let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"

    private var snapshot: PowerSnapshot { monitor.snapshot }
    private var plugged: Bool { snapshot.externalConnected }

    var body: some View {
        PageScaffold("MiniWatts B\(Self.buildNumber)", glow: glowColor, toolbar: AnyView(toolbarButtons),
                     onScrollingChanged: { scrolling in
                         if scrolling { scrollProbe.start() }
                         else { scrollProbe.stop() }
                     }, isolateContent: true, allowsWideColumns: false) {
            heroPanel
            if monitor.isUsingFallbackSampling { sensorRecoveryBanner }
            if monitor.thermal.state.isThrottling { throttleBanner }
            batteryPanel
            presentationControlsLayout {
                LiveActivityControlPanel()
                FloatingMonitorControlPanel()
            }
            forecastPanel
            breakdownPanel
            DashboardLivePanel()
            DashboardSessionPanel()
            if !monitor.sensorsAvailable { sensorNote }
            batteryDiagnosticsPanel
        }
        .sheet(isPresented: $showingSettings) { SettingsView() }
        .sheet(isPresented: $showingProblemReport) { ProblemReportView() }
        .onDisappear { scrollProbe.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { scrollProbe.stop() }
        }
    }

    private var glowColor: Color {
        if monitor.thermal.state.isThrottling { return .mwDanger }
        if snapshot.isWirelessInput { return .mwWireless }
        return plugged ? .mwAccent : .mwLoss
    }

    /// Keep the two high-use controls together while allowing wide windows to
    /// show them side by side. AnyLayout preserves their disclosure state across
    /// an iPad resize or a Duo fold/unfold transition.
    private var presentationControlsLayout: AnyLayout {
        if horizontalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize {
            AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        } else {
            AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
        }
    }

    private var toolbarButtons: some View {
        HStack {
            Button { showingProblemReport = true } label: {
                Label("Problem report", systemImage: "exclamationmark.bubble")
                    .labelStyle(.iconOnly)
            }
            Button { showingSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                .labelStyle(.iconOnly)
                .tint(.mwAccent)
        }
    }

    // MARK: Hero

    private var heroPanel: some View {
        Panel {
            VStack(spacing: 14) {
                ViewThatFits(in: .horizontal) {
                    powerRing(size: 232)
                    powerRing(size: 180)
                }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)

                FlowRow(spacing: 6) {
                    Pill(text: Text(snapshot.statusText),
                         systemImage: plugged ? "bolt.fill" : "battery.50",
                         tint: plugged ? .mwAccent : .mwMuted)
                    if snapshot.isWirelessInput {
                        Pill(text: Text("MagSafe"), systemImage: "wave.3.right", tint: .mwWireless)
                    }
                    if snapshot.holdIsInferred {
                        Pill(text: Text("inferred"), systemImage: "questionmark.circle", tint: .mwLoss)
                    }
                    if monitor.thermal.lowPowerMode || snapshot.lowPowerMode {
                        Pill(text: Text("Low Power"), systemImage: "battery.25", tint: .mwLoss)
                    }
                    Pill(text: Text(monitor.thermal.state.title),
                         systemImage: monitor.thermal.state.symbol,
                         tint: thermalTint)
                }
                SampleFreshnessView(sampledAt: snapshot.date, hasSample: !monitor.live.isEmpty)
            }
        }
    }

    private func powerRing(size: CGFloat) -> some View {
        PowerRing(inputWatts: monitor.headline?.watts,
                  batteryWatts: plugged && snapshot.inputWatts != nil ? snapshot.batteryWatts : nil,
                  fullScale: fullScale, caption: monitor.headline?.caption,
                  tint: glowColor, size: size)
    }

    /// True while charging wirelessly with no way to measure what comes in.
    private var wirelessInputUnmeasurable: Bool {
        plugged && snapshot.inputWatts == nil && snapshot.isWirelessInput
    }



    /// Full scale is the adapter's nameplate when it declares one, so the dial
    /// shows how much of the charger is actually being used.
    private var fullScale: Double {
        guard plugged else { return 15 }
        // With no input reading the dial is showing battery-side watts, which never
        // exceed what the adapter can supply — but a low wireless ceiling would put
        // the needle near full for an ordinary trickle, so keep a floor under it.
        if snapshot.inputWatts == nil { return max(snapshot.adapterRatedWatts ?? 25, 10) }
        return max(snapshot.adapterRatedWatts ?? 30, 5)
    }

    private var thermalTint: Color {
        switch monitor.thermal.state {
        case .nominal: return .mwBattery
        case .fair: return .mwLoss
        default: return .mwDanger
        }
    }

    private var throttleBanner: some View {
        Panel {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "thermometer.high")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color.mwDanger)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Thermal throttling active")
                        .font(.system(size: 14, weight: .semibold))
                    Text(monitor.thermal.state.chargingEffect)
                        .font(.caption)
                        .foregroundStyle(Color.mwMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("\(Text(monitor.thermal.state.title)) for \(Formatting.duration(Date.now.timeIntervalSince(monitor.thermal.stateSince)))")
                        .mwMono(size: 10)
                        .foregroundStyle(Color.mwMuted)
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(Color.mwDanger.opacity(0.45), lineWidth: 1)
        )
    }

    private var sensorRecoveryBanner: some View {
        Panel("Sensor read delayed", systemImage: "exclamationmark.triangle") {
            Text("Waiting for the main sensor read to recover. Limited system readings may continue; power and temperatures can be unavailable.")
                .font(.caption)
                .foregroundStyle(Color.mwMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(Color.mwLoss.opacity(0.45), lineWidth: 1)
        )
    }

    // MARK: Battery

    @ViewBuilder private var forecastPanel: some View {
        if snapshot.externalConnectionObservation == true, snapshot.isCharging,
           !snapshot.isChargingOnHold, let percent = snapshot.percent, percent < 100 {
            Panel("Charge forecast", systemImage: "clock") {
                if let forecast = monitor.chargeForecast {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 10) {
                            if percent < 80 {
                                let seconds = forecast.secondsRemaining(to: 80, from: percent, at: snapshot.date)
                                Metric(caption: "Until 80%", value: Self.forecastDuration(seconds),
                                       tint: .mwBattery, footnote: Self.forecastArrival(seconds, from: snapshot.date),
                                       size: 22)
                            }
                            let seconds = forecast.secondsRemaining(to: 100, from: percent, at: snapshot.date)
                            Metric(caption: "Until 100%", value: Self.forecastDuration(seconds),
                                   tint: .mwBattery, footnote: Self.forecastArrival(seconds, from: snapshot.date),
                                   size: 22)
                        }
                        Text("Based on observed battery-level changes. Times after 80% use a typical taper and are approximate. Charging limits and optimized charging may prevent reaching 100%.")
                            .font(.caption2).foregroundStyle(Color.mwMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    EmptyNote(text: "Waiting for two battery-level changes to estimate the remaining time.",
                              systemImage: "clock")
                }
            }
        }
    }

    private static func forecastDuration(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0, seconds < 7 * 24 * 3600 else { return "—" }
        let minutes = max((seconds / 60).rounded(.up), 1)
        return Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .narrow))
    }

    private static func forecastArrival(_ seconds: TimeInterval?, from date: Date) -> Text? {
        guard let seconds, seconds.isFinite, seconds >= 0, seconds < 7 * 24 * 3600 else { return nil }
        return Text(verbatim: "≈ " + date.addingTimeInterval(seconds).formatted(date: .omitted, time: .shortened))
    }

    private var batteryPanel: some View {
        Panel("Battery", systemImage: "battery.100") {
            VStack(spacing: 12) {
                if let percent = snapshot.percent {
                    BarRow(title: Text("Charge level"),
                           detail: "\(percent)%",
                           fraction: Double(percent) / 100,
                           tint: percent <= 20 ? .mwDanger : .mwBattery,
                           subtitle: snapshot.timeRemainingMinutes.map { minutes in
                               // Two whole sentences rather than a fragment glued to a
                               // number: word order around the duration is not the same
                               // in every language.
                               let remaining = Formatting.minutesRemaining(minutes)
                               return snapshot.isCharging ? Text("full in \(remaining)")
                                                          : Text("empty in \(remaining)")
                           })
                }
                HStack(alignment: .top, spacing: 10) {
                    Metric(caption: "Cell voltage",
                           value: snapshot.batteryVoltage.map { String(format: "%.2f", $0) } ?? "—",
                           unit: "V", size: 20)
                    Metric(caption: "Cell current",
                           value: snapshot.batteryCurrent.map { String(format: "%.2f", $0) } ?? "—",
                           unit: "A",
                           tint: (snapshot.batteryCurrent ?? 0) > 0 ? .mwBattery : .primary,
                           size: 20)
                    Metric(caption: "Cell temp",
                           value: snapshot.batteryTemperature.map { String(format: "%.1f", $0) } ?? "—",
                           unit: "°C",
                           tint: snapshot.batteryTemperature.map { Color.mwTemperature($0) } ?? .primary,
                           size: 20)
                }
            }
        }
    }

    private var batteryDiagnosticsPanel: some View {
        Panel("Battery diagnostics", systemImage: "stethoscope",
              trailing: snapshot.percent.map { Text(verbatim: "\($0)%") }) {
            DisclosureGroup("Battery source details") {
              VStack(alignment: .leading, spacing: 8) {
                DetailRow(label: "Selected source", value: monitor.batteryLevelSource)
                DetailRow(label: "Last sampled",
                          value: monitor.batteryLevelSampledAt.map(Formatting.timestamp))
                Text(verbatim: monitor.batteryLevelCandidates)
                    .font(.caption.monospaced())
                    .foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("System battery readings")
                    .accessibilityValue(monitor.batteryLevelCandidates)
                Button { showingProblemReport = true } label: {
                    Label("Export diagnostic report", systemImage: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                }
                .tint(.mwAccent)
              }
              .padding(.top, 8)
            }
            .font(.subheadline)
        }
    }

    // MARK: Breakdown

    private var breakdownPanel: some View {
        Panel("Power path", systemImage: "arrow.triangle.branch",
              trailing: snapshot.adapterUtilisation.map { Text("\(Int($0 * 100))% of adapter") }) {
            VStack(spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Metric(caption: "At phone port / coil",
                           value: snapshot.inputWatts.map(Formatting.watts) ?? "—",
                           unit: "W", tint: .mwAccent, size: 22)
                    Metric(caption: "Into cell",
                           value: snapshot.batteryWatts.map { Formatting.watts(max($0, 0)) } ?? "—",
                           unit: "W", tint: .mwBattery, size: 22)
                }
                HStack(alignment: .top, spacing: 10) {
                    Metric(caption: "Not into cell",
                           value: snapshot.notToCellWatts.map(Formatting.watts) ?? "—",
                           unit: "W", tint: .mwLoss, size: 22)
                    Metric(caption: "Input to cell",
                           value: snapshot.inputToCellPercent.map { String(format: "%.0f", $0) } ?? "—",
                           unit: "%",
                           tint: cellShareTint,
                           footnote: Text("cell watts ÷ charger watts"),
                           size: 22)
                }
                if let input = snapshot.inputWatts, input > 0.5,
                   let battery = snapshot.batteryWatts, battery > 0, battery <= input {
                    PowerFlowBar(input: input, toBattery: battery)
                }
                if snapshot.partialInputWatts != nil {
                    InputPowerWarning(snapshot: snapshot)
                } else if wirelessInputUnmeasurable {
                    EmptyNote(text: "Charging wirelessly. The charge IC exposes the coil's voltage but no current to pair with it, so the power coming in cannot be measured — only what reaches the cell. The figure the charger reports about itself is a ceiling, not a reading, and does not move.",
                              systemImage: "wave.3.right")
                }
                HighPowerCaution()
            }
        }
    }

    private var cellShareTint: Color {
        guard let share = snapshot.inputToCellPercent else { return .primary }
        return share >= 85 ? .mwBattery : (share >= 70 ? .mwLoss : .mwDanger)
    }

    private var sensorNote: some View {
        Panel("Sensors", systemImage: "sensor") {
            EmptyNote(text: "No HID power sensors were found. On the simulator this is expected — IOKit reads the Mac's battery and the phone's PMU sensors do not exist. Run on the device for real numbers.",
                      systemImage: "exclamationmark.triangle")
        }
    }
}

/// Keep chart preparation and session formatting in the lazy rows that use them.
private struct DashboardLivePanel: View {
    @Environment(PowerMonitor.self) private var monitor

    var body: some View {
        Panel("Last 3 minutes", systemImage: "waveform.path.ecg",
              trailing: Text("\(monitor.live.count) samples")) {
            VStack(alignment: .leading, spacing: 8) {
                LivePowerChart(samples: monitor.live)
                HStack(spacing: 14) {
                    LegendDot(color: .mwAccent, text: "From charger")
                    LegendDot(color: .mwBattery, text: "Into battery", dashed: true)
                }
            }
        }
    }
}

private struct DashboardSessionPanel: View {
    @Environment(PowerMonitor.self) private var monitor

    var body: some View {
        Panel("This charge", systemImage: "sum",
              trailing: monitor.currentSession.map { Text(verbatim: Formatting.duration($0.duration)) } ?? Text("idle")) {
            if monitor.currentSession != nil {
                let totals = monitor.sessionTotals
                VStack(spacing: 12) {
                    HStack(alignment: .top, spacing: 10) {
                        Metric(caption: "Delivered",
                               value: totals.measuredInputWattHours.map { String(format: "%.2f", $0) } ?? "—",
                               unit: "Wh", tint: .mwAccent, size: 20)
                        Metric(caption: "Into cell",
                               value: totals.measuredBatteryWattHours.map {
                                   String(format: "%.2f", $0)
                               } ?? "—",
                               unit: "Wh", tint: .mwBattery, size: 20)
                    }
                    HStack(alignment: .top, spacing: 10) {
                        Metric(caption: "Into cell",
                               value: totals.measuredBatteryMilliAmpHours.map {
                                   String(format: "%.0f", $0)
                               } ?? "—",
                               unit: "mAh", size: 20)
                        Metric(caption: "Input to cell",
                               value: totals.inputToCellPercent.map { String(format: "%.0f", $0) } ?? "—",
                               unit: "%", tint: .mwLoss, size: 20)
                    }
                }
            } else {
                EmptyNote(text: "Plug in to start measuring. Energy is integrated from the live sensors while the app is open, and saved to History when you unplug.",
                          systemImage: "powerplug")
            }
        }
    }
}

/// Charger-side power versus cell-side power. The difference includes system
/// consumption as well as conversion losses, not just heat.
struct PowerFlowBar: View {
    let input: Double
    let toBattery: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            GeometryReader { geometry in
                let stored = CGFloat(min(toBattery / input, 1))
                HStack(spacing: 2) {
                    Capsule()
                        .fill(Theme.gradient(.mwBattery))
                        .frame(width: max(2, geometry.size.width * stored - 1))
                    Capsule()
                        .fill(Theme.gradient(.mwLoss).opacity(0.7))
                }
            }
            .frame(height: 8)
            HStack {
                Text("into cell").font(.caption2).foregroundStyle(Color.mwBattery)
                Spacer()
                Text("system load + losses").font(.caption2).foregroundStyle(Color.mwLoss)
            }
        }
    }
}

struct LegendDot: View {
    let color: Color
    let text: LocalizedStringResource
    var dashed: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            // One stroked line with a dash pattern, rather than two capsules —
            // the second capsule used to be offset out of its own frame and
            // landed on top of the label.
            LegendLine()
                .stroke(color, style: StrokeStyle(lineWidth: 2.5,
                                                  lineCap: .round,
                                                  dash: dashed ? [3.5, 3.5] : []))
                .frame(width: 16, height: 2.5)
            Text(text)
                .font(.caption2)
                .foregroundStyle(Color.mwMuted)
        }
    }
}

nonisolated private struct LegendLine: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

/// A wrapping row of pills. `LazyVGrid` cannot do variable-width items on iOS 17,
/// so the layout is done by hand.
nonisolated struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if rowWidth > 0, rowWidth + spacing + size.width > width {
                totalHeight += rowHeight + spacing
                rowWidth = size.width
                rowHeight = size.height
            } else {
                rowWidth += (rowWidth > 0 ? spacing : 0) + size.width
                rowHeight = max(rowHeight, size.height)
            }
        }
        return CGSize(width: width, height: totalHeight + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
