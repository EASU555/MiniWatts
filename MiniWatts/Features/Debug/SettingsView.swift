import SwiftUI

struct SettingsView: View {
    @Environment(BatteryArchive.self) private var archive
    @Environment(PowerMonitor.self) private var monitor
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showingProblemReport = false
    @State private var batteryEnergyDraft: String?
    @FocusState private var editingBatteryEnergy: Bool

    var body: some View {
        @Bindable var monitor = monitor
        NavigationStack {
            ZStack {
                Backdrop(glow: .mwAccent, glowIntensity: 0.6)
                ScrollView {
                    LazyVStack(spacing: 14) {
                        diagnosticsPanel
                        recordingPanel(keepAwake: $monitor.keepScreenAwakeWhileCharging)
                        capacityPanel
                        devicePanel
                        aboutPanel
                        #if DEBUG
                        rawDataLink
                        #endif
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 24)
                    .frame(maxWidth: 720)
                    .frame(maxWidth: .infinity)
                    // Pinned to the container's width so nothing inside can widen the
                    // scroll content. A paragraph inside an HStack reports an enormous
                    // ideal width — the text unwrapped onto one line — and
                    // `.frame(maxWidth: .infinity)` only expands, it does not clamp, so
                    // that width propagates up and the page starts scrolling sideways.
                    .containerRelativeFrame(.horizontal)
                }
            }
            .navigationTitle("Settings")
            .sheet(isPresented: $showingProblemReport) { ProblemReportView() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    AppVersionBadge()
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        commitBatteryEnergy()
                        dismiss()
                    }
                    .tint(.mwAccent)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    if editingBatteryEnergy {
                        Spacer()
                        Button("Done") { commitBatteryEnergy() }.tint(.mwAccent)
                    }
                }
            }
            .onChange(of: editingBatteryEnergy) { _, editing in
                if !editing { commitBatteryEnergy() }
            }
            .onDisappear { commitBatteryEnergy() }
        }
    }

    private func recordingPanel(keepAwake: Binding<Bool>) -> some View {
        Panel("Recording", systemImage: "record.circle") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: keepAwake) {
                    Text("Keep the screen on while charging")
                        .font(.subheadline.weight(.medium))
                }
                .tint(.mwAccent)
                Text("With this on, the screen stays awake while charging. The floating monitor can continue sensor sampling after MiniWatts enters the background; a Live Activity alone cannot.")
                    .font(.caption)
                    .foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
                DisclosureGroup("How charge recording works") {
                  Text("A charge session survives the app being backgrounded: it ends when you unplug, not when you switch away. Any stretch the app missed is left out of the totals rather than estimated, and the session says how much of itself was actually measured.")
                    .font(.caption)
                    .foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
            }
        }
    }

    private var capacityPanel: some View {
        Panel("Battery energy", systemImage: "battery.100.bolt") {
            VStack(alignment: .leading, spacing: 12) {
                batteryEnergyField
                Text("Enter 1–100 Wh, then tap Done to save.")
                    .font(.caption)
                    .foregroundStyle(Color.mwMuted)
                if let rating = monitor.modelBatteryRating {
                    HStack {
                        Text("Model reference battery energy")
                        Spacer()
                        Text(verbatim: String(format: "%.2f Wh", rating)).monospacedDigit()
                        Button("Use") { saveBatteryEnergy(rating) }
                    }
                    .font(.caption)
                }
                Text("Used for discharge estimates and level comparison, not battery percentage.")
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Text("Used only for the %-rate estimate, which is the sole way to see discharge power: no discharge-current sensor is exposed to a sandboxed app. Look up your model's rating — an iPhone 17 Pro Max is about 19.7 Wh — and enter it here.")
                    .font(.caption)
                    .foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
                if let designCapacity = monitor.snapshot.designCapacity, designCapacity > 0 {
                    Text("This is your saved fallback. The current estimate uses the capacity reported by the device.")
                        .font(.caption)
                        .foregroundStyle(Color.mwMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    EmptyNote(text: "IOKit reported a design capacity of \(designCapacity) mAh on this system, so that value is being used instead.",
                              systemImage: "checkmark.circle")
                } else if let (day, wh) = archive.energyEstimate(for: monitor.deviceModelIdentifier) {
                    HStack {
                        Text("Estimate from \(day) at 3.87 V: \(wh.formatted()) Wh")
                            .foregroundStyle(Color.mwMuted)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if abs(monitor.configuredBatteryWattHours - wh) > 0.005 {
                            Button("Use") { saveBatteryEnergy(wh) }
                        }
                    }
                    .font(.caption)
                }
            }
        }
    }

    private var batteryEnergyField: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        let field = Binding(
            get: { batteryEnergyDraft ?? formattedEnergy(monitor.configuredBatteryWattHours) },
            set: { batteryEnergyDraft = $0 }
        )
        let stepper = Binding(
            get: {
                batteryEnergyDraft.flatMap { BatteryEnergyInput.parse($0, locale: locale) }
                    ?? monitor.configuredBatteryWattHours
            },
            set: { saveBatteryEnergy($0) }
        )

        return layout {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                TextField("Battery energy", text: field, prompt: Text(verbatim: "0.00"))
                    .keyboardType(.decimalPad)
                    .focused($editingBatteryEnergy)
                    .onSubmit { commitBatteryEnergy() }
                    .mwReadout(size: 26)
                    .foregroundStyle(Color.mwAccent)
                    .frame(minWidth: 88, maxWidth: 148, minHeight: 44)
                    .padding(.horizontal, 8)
                    .background(Color.mwAccent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                Text(verbatim: "Wh")
                    .foregroundStyle(Color.mwMuted)
            }
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            Stepper("Battery energy", value: stepper, in: BatteryEnergyInput.range, step: 0.1)
                .labelsHidden()
                .accessibilityValue(Text("\(formattedEnergy(stepper.wrappedValue)) Wh"))
        }
    }

    private func formattedEnergy(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(2)).grouping(.never).locale(locale))
    }

    private func commitBatteryEnergy() {
        if let draft = batteryEnergyDraft, let value = BatteryEnergyInput.parse(draft, locale: locale) {
            saveBatteryEnergy(value)
        } else {
            batteryEnergyDraft = nil
            editingBatteryEnergy = false
        }
    }

    private func saveBatteryEnergy(_ value: Double) {
        batteryEnergyDraft = nil
        editingBatteryEnergy = false
        let normalized = BatteryEnergyInput.normalized(value)
        if normalized != monitor.configuredBatteryWattHours {
            monitor.configuredBatteryWattHours = normalized
        }
    }

    private var devicePanel: some View {
        Panel("Device", systemImage: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone") {
            VStack(spacing: 0) {
                DetailRow(label: "Model identifier", value: monitor.deviceModelIdentifier)
                DetailRow(label: "System", value: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
                DetailRow(label: "Charge level",
                          value: monitor.snapshot.percent.map { "\($0)% · \(monitor.batteryLevelSource)" })
                DetailRow(label: "Battery sources", value: monitor.batteryLevelCandidates)
                DetailRow(label: "HID sensors",
                          value: monitor.sensorsAvailable
                              ? String(localized: "available") : String(localized: "unavailable"))
                DetailRow(label: "Cycle count", value: monitor.snapshot.cycleCount.map(String.init))
                DetailRow(label: "Battery health",
                          value: monitor.snapshot.healthPercent.map { String(format: "%.0f%%", $0) })
                if let day = archive.days.first {
                    DetailRow(label: "Latest battery log", value: day.id)
                    DetailRow(label: "Cycles in log", value: day.cycles?.formatted())
                    DetailRow(label: "Maximum capacity in log", value: day.maximumPercent.map { "\($0.formatted())%" })
                } else {
                    EmptyNote(text: "Import Analytics files under History → Battery archive to see cycle count and capacity when available.")
                }
            }
        }
    }

    private var diagnosticsPanel: some View {
        Panel("Diagnostics", systemImage: "stethoscope") {
            VStack(alignment: .leading, spacing: 10) {
                Text("The report stays on this iPhone until you choose where to share it. It contains recent probe state and sensor names, but no serial number or account information.")
                    .font(.caption)
                    .foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Button { showingProblemReport = true } label: {
                    Label("Problem report", systemImage: "exclamationmark.bubble")
                        .font(.system(size: 14, weight: .semibold))
                }
                .tint(.mwAccent)
            }
        }
    }

    #if DEBUG
    /// Debug builds only, so it is absent from the distributed ipa: the raw dump
    /// is a development tool and nobody should have to explain it to a user. It
    /// stays reachable the way it is actually used — attached to Xcode.
    private var rawDataLink: some View {
        NavigationLink {
            DebugView()
        } label: {
            Panel {
                HStack(spacing: 10) {
                    Image(systemName: "ladybug")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.mwMuted)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Raw data")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text("Every value the probes returned, unedited.")
                            .font(.caption)
                            .foregroundStyle(Color.mwMuted)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.mwMuted)
                }
            }
        }
        .buttonStyle(.plain)
    }
    #endif

    private var aboutPanel: some View {
        Panel("About", systemImage: "info.circle") {
            VStack(alignment: .leading, spacing: 10) {
                Text("MiniWatts reads the phone's own power management sensors through private frameworks — IOKit, IOHIDEventSystemClient and BatteryCenter. Nothing leaves the device and nothing is written outside the app's own container.")
                    .font(.caption)
                    .foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Those APIs are private, so this build is for sideloading only: it cannot pass App Store review, and any iOS update may change or remove what it reads.")
                    .font(.caption)
                    .foregroundStyle(Color.mwMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
