import ActivityKit
import Foundation

/// The reading given the compact Dynamic Island's limited space. The expanded
/// presentation still shows every available measurement.
nonisolated enum LiveActivityMetric: String, Codable, CaseIterable, Identifiable, Sendable {
    case chargingPower
    case socTemperature
    case batteryTemperature
    case hottestTemperature

    var id: Self { self }
}

/// The live activity shown on the Lock Screen, in the Dynamic Island and in StandBy
/// while a charger is connected.
///
/// Compiled into both targets: the app starts and updates the activity, the widget
/// extension renders it. ActivityKit matches the two by this type.
///
/// It is only ever updated by the app, while the app is running. Nothing pushes to
/// it from outside — push updates need an APNs server and a certificate tied to a
/// developer team, and a sideloaded copy re-signed with someone else's Apple ID
/// would never receive them. So every update carries a stale date, and the
/// extension says the reading is out of date rather than showing an old number as
/// if it were current.
nonisolated struct ChargeActivityAttributes: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        let date: Date
        let watts: Double?
        let powerIsBatterySide: Bool
        let externalConnected: Bool
        let batteryPercent: Int?
        let socTemperature: Double?
        let batteryTemperature: Double?
        let hottestTemperature: Double?
        let hottestSensorName: String?
        let selectedMetric: LiveActivityMetric
        let isWireless: Bool
    }

    /// When the user enabled the persistent Live Activity.
    var startedAt: Date
    var startPercent: Int?
}
