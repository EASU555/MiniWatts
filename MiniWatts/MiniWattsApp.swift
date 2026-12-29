import AppIntents
import SwiftUI

@main
struct MiniWattsApp: App {
    @State private var monitor: PowerMonitor
    @State private var archive: BatteryArchive
    @State private var showingSharedLog = false
    @State private var pictureInPicture = TelemetryPictureInPictureController()

    init() {
        let monitor = PowerMonitor()
        _monitor = State(initialValue: monitor)
        let archive = BatteryArchive(model: monitor.deviceModelIdentifier)
        _archive = State(initialValue: archive)
        AppDependencyManager.shared.add(dependency: archive)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .task { await archive.load() }
                .onOpenURL { url in
                    guard url.isFileURL else { return }
                    showingSharedLog = true
                    Task { await archive.ingest([.file(url, openedInApp: true)], shared: true) }
                }
                .sheet(isPresented: $showingSharedLog) {
                    NavigationStack {
                        BatteryArchiveView()
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("Done") { showingSharedLog = false }
                                }
                            }
                    }
                }
                .environment(archive)
                .environment(monitor)
                .environment(pictureInPicture)
        }
    }
}
