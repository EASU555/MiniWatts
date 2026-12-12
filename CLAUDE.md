# MiniWatts

Sideload-only iPhone battery instrument. Private APIs; never App Store safe.

The method for reading the PMU — dlsym'd IOKit, `IOHIDEventSystemClient` on usage
pages `0xff08` and `0xff00` — and the first version of the *Verified blocked* list
below are taken from
[ios-charging-monitor](https://github.com/gregsramblings/ios-charging-monitor)
(ChargeSpeed, MIT). What is built on that is this project's own: the five screens,
the thermal zone mapping, the USB-PD inspector, the energy integration and session
history, and everything under *Sensor notes*, which the blocked list has since grown
by several entries.

## Build and run

- Product/runtime priority is **iOS 27**. When a behavior or API choice conflicts
  with older releases, keep the iOS 27 path correct and remove the legacy
  workaround rather than weakening the iOS 27 experience. The deployment target
  may remain lower only while that has no behavioral cost.
- Plain Xcode project, no XcodeGen, no packages. `PBXFileSystemSynchronizedRootGroup`:
  new files under `MiniWatts/` join the target automatically, do not edit the pbxproj.
- iOS 17 deployment target, **Swift 6** language mode, Xcode 26+ required
  (`nonisolated` on type and extension declarations is Swift 6.2).
- `./scripts/build-ipa.sh` — unsigned ipa, the distributable one; runs
  `verify-clean.sh` on itself and fails if the artifact carries identifying data.
- `TEAM_ID=… ./scripts/build-ipa.sh signed` — for your own device. No default team
  lives in this repo; `DEVELOPMENT_TEAM` is empty in the pbxproj and Xcode will
  write yours back into it if you pick one in the UI. Do not commit that.
- `.github/workflows/build.yml` builds, verifies and (on a `v*` tag) releases.
- The simulator reads the **Mac's** battery through IOKit and has no HID sensors:
  fine for layout and for the adapter/PD panels, useless for anything sensor-driven.

## Layout

- `Core/Sensors/` — the probes. `IOKitBattery` (dlsym'd IOKit + powerd), `HIDSensors`
  (`IOHIDEventSystemClient`, one client per process, created once), `BatteryCenterBridge`,
  `ThermalMonitor` (`ProcessInfo.thermalState`, public API), `SensorCatalog`
  (name → zone/label by whole-word keyword, never exact).
  `SystemCPULoadReader` samples Mach `HOST_CPU_LOAD_INFO` once per sensor tick;
  adjacent aggregate tick deltas yield whole-device CPU busy time, not this app's
  process usage, clock speed, or power. A missing or unchanged counter is nil.
  `NetworkTrafficReader` uses public `getifaddrs` link-layer byte counters for
  whole-device Wi-Fi/cellular upload and download rates. It excludes tunnels to
  avoid double counting, handles 32-bit wrap and path changes, and needs two
  adjacent samples; it does not send network traffic or measure per-app usage.
- `Core/Model/` — `PowerSnapshot` merges all four sources and owns every derived value.
  Anything derived from the HID readings is resolved **once, in `init`, and stored** —
  it used to be computed per access, which meant a body asking for the battery
  temperature four times did four linear scans and called `SensorCatalog.zone(for:)`
  (which lowercases and splits) once per sensor per scan. Registry lookups stay
  computed: those are single hash hits. Also here:
  `EnergyAccumulator` integrates ∫V·I dt; `ChargeSession` + `SessionStore` persist charges
  as a primary JSON file and safety copy in Application Support.
- `Core/PowerMonitor.swift` — `@Observable`, 1 s tick, drives everything and owns session
  lifecycle. Injected once in `MiniWattsApp`, read via `@Environment(PowerMonitor.self)`.
  `headline` lives here rather than on the snapshot: its last fallback is the %-rate
  estimate, which is derived across several snapshots and so is not a snapshot's to give.
- `Core/LiveActivity/` — the shared ActivityKit attributes and the app-side controller.
  The personal build starts it only from the dashboard toggle, attempts one-second
  updates and gives each update a 30-second `staleDate`. It re-adopts ActivityKit's
  system-owned activity if the local reference is lost and replaces an activity that
  remains stuck in `.pending`. `MiniWattsLiveActivity/` is the WidgetKit extension
  that renders the Lock Screen and Dynamic Island presentations. An explicit
  restart supersedes any unfinished lifecycle task; a stalled ActivityKit end
  worker has a four-second lease so cleanup can retry. Never request a replacement
  while a retiring activity is still active, stale or pending, including after the
  twelve-second release deadline. Coordinated restarts temporarily release PiP first,
  wait for a replacement to become active, then restore the window and its hidden
  state. `RootView` supplies those AVKit hooks; automatic foreground reconciliation
  does not interrupt PiP. A stale activity is updated in place unless an update
  actually timed out; that timeout still uses the existing recovery path.
  ActivityKit acceptance is not proof of island visibility.
  User changes to island display options are coalesced for 800 ms, then trigger
  an ActivityKit-only restart with the latest selections. Disabling the activity
  cancels that pending restart. In the background, keep sending samples to the
  current activity and defer replacement until foreground. Only a coordinated
  restart should release and restore PiP.
  Island temperature colors use iOS system thermal state (nominal/fair green,
  serious yellow, critical red), not sensor-specific Celsius limits. Power and
  network colors are magnitude bands, not health alarms; nil or stale data is gray.
  Sample age uses the last actual sample timestamp and remains visible while stale;
  connection duration uses the observed plugged-in session start and becomes
  unavailable on stale/unknown connection. Both use system-rendered timer text.
  Battery peak is the maximum observed since this app process started, even when
  unplugged; sampling gaps may hide a higher peak, and a new process resets it.
  Numeric per-component temperature rates reuse source-stable continuous trend
  windows and remain selectable independently of the optional trend arrows.
- `Features/PictureInPicture/` — converts the current snapshot to a 640×360 SwiftUI
  instrument frame, then enqueues it on `AVSampleBufferDisplayLayer` for a user-started
  `AVPictureInPictureController`. Power and temperatures are independently selectable;
  the combined mode can be one page or a four-second two-page rotation. Start attempts
  have a bounded watchdog and discard a wedged AVKit controller, so a missing delegate
  callback cannot leave Settings spinning until process restart. Observe AVKit's
  active state as well as its delegate callbacks. When PiP disappears unexpectedly,
  restore the hidden 0.1 pt carrier to visible size and recreate the VideoCall
  source before the next start. The dashboard has a reset-and-reopen action for a
  transition that remains wedged despite automatic reconciliation. If a coordinated
  activity restart cannot restore PiP off-screen, preserve the resume/hidden intent
  and retry once upon a foreground return; an explicit stop cancels that intent.
  Sampling-gap reports include the observed PiP and app state on resumption, which
  does not prove why the process stopped receiving execution time.
- `Design/` — palette (`Color.mw(light:dark:)`, no asset catalog entries), `Panel`/
  `Metric`/`Pill`/`BarRow`, `PowerRing`, Swift Charts wrappers, `PhoneHeatMap`.
- App and extension target iPhone and iPad; phone/tablet orientations and regular
  versus compact width can change while the app runs. Wide dashboard controls use
  the same view identities in an adaptive layout; iPad never displays the iPhone
  heat-map silhouette as a physical sensor map. Full native Duo behavior requires
  an iOS 27.1 SDK and should be tested on Duo hardware or a current simulator.
- `Features/` — one folder per tab, plus Settings. `DebugView` (Raw data) is
  `#if DEBUG` only and reached from the bottom of Settings, not the main toolbar.

## Swift 6 isolation

The project sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, so everything is
main-actor isolated unless it says otherwise. Consequences that have already bitten:

- **`Theme.swift` must stay `nonisolated`.** `Color.mw` builds a `UIColor` with a
  trait-resolution closure, and UIKit calls that from whatever thread is resolving a
  dynamic colour while rendering. Under Swift 6 the compiler inserts an executor
  check there, and the app **traps on the first frame that paints a gradient**. It
  compiles fine either way — this is a runtime crash, not a build error.
- The whole `Core/` layer is `nonisolated`: it has no UI in it, and nonisolated
  protocol requirements (`Shape`, `Layout`, `Identifiable`, `Codable`) cannot be
  witnessed by main-actor-isolated members. `PowerMonitor` and `ThermalMonitor`
  stay on the main actor — they are `@Observable` UI state.
- `deinit` is nonisolated in Swift 6 and cannot touch isolated stored properties.
  `ThermalMonitor` therefore has no notification observers to tear down; it is
  polled from the one-second tick instead, which costs nothing and covers the same
  ground (nothing observes a change made while the app is suspended anyway).

## Sessions and the app lifecycle

A charge session ends when the **charger is unplugged**, not when the app leaves the
foreground. Three things make that work and they are easy to undo by accident:

- `RootView` calls `monitor.pause()` on `.background` only, except while the user-started
  floating Picture in Picture monitor is active or transitioning. A Live Activity
  alone does **not** grant background sensor execution. `BackgroundSamplingPolicy`
  covers the PiP start/active/stop states, and the report's `coexistence` events
  correlate PiP, ActivityKit, scene phase and sample age. The app used to call a `stop()`
  that closed the session on anything that was not `.active`, and `.inactive` fires for
  a pulled-down Control Center, the app switcher, an incoming call and the screen
  locking — so an overnight charge was recorded as a scatter of two-minute fragments.
- `closeSessionIfNeeded` dates the end from `lastConnectedObservation`, the last tick
  that actually saw a charger, not from `.now`. Unplug while the app is suspended and
  the first tick after it wakes is the first that knows; `.now` there would stretch the
  session across however long the app was away.
- `externalConnectionObservation` is optional: failed/empty registry and powerd
  reads are **unknown**, not an unplug. Only an explicit false closes a session.
  Unknown/pause breaks energy and thermal/rate continuity without clearing totals.
  Screen-awake policy may retain the last confirmed plug state; live measurements
  must not use that retained state to invent charge/discharge power.
- `SensorSamplingGate` gates every read and its publication. A queued battery
  notification or PiP pulse cannot start a probe while paused, and the result of
  a read started before pause cannot publish after a restart. Keep at most one
  blocking probe in flight.
- Settings has *keep the screen on while charging*, default on, applied in `RootView`
  (`isIdleTimerDisabled`) and gated on the phone being plugged in. Sensors can only be
  read in the foreground unless PiP has established its playback background session,
  so without PiP the
  screen locks and a full charge cannot be recorded. UIKit stays in the view layer;
  `Core` only holds the preference.

`SessionStore` encodes and writes on its own serial queue, coalescing bursts, and the
load in `PowerMonitor.init` is a `Task`. At the ceiling — 60 sessions × 1,500 samples —
the file is several megabytes, and doing that inline was a stall before the first frame
and again every thirty seconds during a charge. Each successful save also updates a
second JSON safety copy. A damaged primary is recovered from that copy; two unreadable
copies are **not** treated as empty history. The History page shows load/write failures
and offers a safe retry. `persist()` remains a no-op until a valid load completes,
or a save landing before the load could truncate history to nothing. Explicit Delete
All writes an empty primary **and** backup so old sessions cannot reappear on restart.

Session and sample percentages are optional. `recordPercent` establishes the first
valid baseline rather than substituting zero, and a missing current endpoint leaves
the gain unavailable. Old integer JSON still decodes. Do not repair older invented
zero baselines without original evidence. `EnergyTotals.integratedSeconds` counts
the union of measured intervals, not the maximum channel coverage; legacy coverage
is only a lower bound because it did not preserve overlap information. Summaries
sum only measured channels, and paired energy alone determines their weighted share.

`startsNewSegment` marks the next saved real sample after an explicit pause or
unknown connection. Preserve this flag when thinning long records. History chart
series break on it and missing channel values; time spacing alone is not proof of
a gap because old records have been thinned. The session detail toolbar exports
a local CSV using `SessionCSVExporter` off the main actor. It contains metadata,
channel coverage and saved samples (usually five-second spacing, not a continuous
raw trace), UTC timestamps, blanks for unknowns and a continuity marker. Export
does not upload anything. See `docs/functional-reliability.md` for regression and
device validation scope.

## Localization

UI copy is in a String Catalog. Slots are typed by what they actually carry:

| Kind | Type | Examples |
| --- | --- | --- |
| Always copy | `LocalizedStringResource` | `Panel.title`, `Metric.caption`, `EmptyNote.text`, `DetailRow.label` |
| Always a measurement | `String` | `Metric.value`/`unit`, `BarRow.detail` |
| Either, decided per call | `Text` | `Panel.trailing`, `Pill.text`, `BarRow.title`/`subtitle`, `Metric.footnote` |

**`Text(someString)` is the non-localising overload.** Passing a `String` variable
where copy was meant does not just skip translation at runtime — the extractor has
nothing to extract either, so the string never reaches the catalog and nothing ever
flags it. That is how 49 user-visible strings were silently English-only after the
project had supposedly been localised: every `DetailRow` label, the five sentences of
`AdapterView.headroomReason`, the live-rail names, the session fallback titles, and
the Left/Right/Case/Internal/Wired/Wireless strings that `BatteryCenterBridge` used to
build in English inside the model. If a slot carries copy, type it
`LocalizedStringResource` or `Text` — never `String`. `DetailRow` has two initialisers
for exactly this: `label:` for copy, `rawLabel:` for an IOKit key.

`Text("…")` is extracted, `Text(verbatim:)` is not. The mixed slots exist because a
panel header reads `12 sensors` on one screen and `iPhone17,2` on the next, and a
hardware name must never reach the catalog as a lookup key. `SensorCatalog.label(for:)`
returns `LocalizedStringResource?` — nil means "show the raw sensor name".

Watch for: `String(format:)` still hardcodes the decimal separator, and
`Formatting.duration` hardcodes h/m/s. `Formatting.timestamp`/`clock` were moved to
`Date.FormatStyle` and do follow the locale.

## Verified blocked (don't retry)

**Sandbox, iOS 26/27.** `IOPMPowerSource` registry keys beyond `BatteryInstalled`/
`ExternalConnected`; `IOReport`; `IOPMCopyBatteryInfo`; `IOPSCopyChargeStatus`,
`IOPSCopyBatteryLevelLimits`, `IOPSCopyPowerSourcesInfoPrecise` (all
`kIOReturnNotPrivileged`); PowerUI XPC (Optimized Charging, charge limit); powerd
`Time to Empty` (always 0).

**Accessory battery levels are gone.** `BatteryCenter.framework` still loads from a
normal sandbox and `BCBatteryDeviceController` still exists, but:

- `+sharedInstance` **no longer exists** on iOS 26+ — the selector is not even in the
  framework binary. The controller is allocated with `+new` now, and
  `-addBatteryDeviceObserver:queue:` (protocol `BCBatteryDeviceObserving`, callback
  `connectedDevicesDidChange:`) is what starts collection.
- Even then `connectedDevices` returns an empty array, while the system Batteries
  widget shows the same devices. The console says it plainly:
  `(<_BCPowerSourceController: …>) Failed to obtain power sources info`. The
  controller's XPC to powerd is denied; it fails quietly and returns nothing.
- There is no public API either. Apple Watch is reachable only by shipping a
  watchOS companion app and sending `WKInterfaceDevice.batteryLevel` over
  `WatchConnectivity`. AirPods have no route at all — CoreBluetooth's standard
  Battery Service is not exposed by them, and ExternalAccessory is MFi-only.

The Devices tab therefore shows this iPhone and a placeholder. The card-rendering
code is still there and lights up if BatteryCenter ever answers again.

**No wireless input current.** Enumerating all 75 HID services on an iPhone 17 finds
eleven sensors on usage page `0xff08` and no `IQ1u` — the charge IC exposes the coil
voltage (`Charger VQ1u`) and nothing to multiply it by. Wireless input power cannot
be measured. The dial falls back to the battery-side figure and says "into battery".

**The adapter's voltage and current are a ceiling, not a reading.** Two MagSafe
samples minutes apart both reported `AdapterVoltage 6800` × `Current 661` while the
current into the cell fell from 0.76 A to 0.51 A; over USB-C the same pair equals the
`UsbHvcMenu` profile's `MaxVoltage` × `MaxCurrent` exactly (5 V × 3 A) while the phone
drew 3.9 W. Use it for the rating, never for live draw.

**No discharge-current sensor exists.** Discharge power comes from the %-rate estimate
against a pack energy the user sets in Settings.

## Sensor notes (iPhone 17 / iPhone18,4)

- `PMU tcal` reads exactly 51.8 °C in every sample while its neighbours move several
  degrees. It is a calibration constant. Excluded from anything that ranks sensors by
  heat, still listed in its zone — and that exclusion has to happen at the **grouping**,
  not only at `hottestSensor`. `temperaturesByZone` used to sort a zone's readings by
  value and hand out `.first`, which made `tcal` the SoC zone's representative: the heat
  map showed a permanently red 52° SoC pin while the "Hottest" readout an inch below it,
  which did exclude `tcal`, said 44°. `ZoneTemperatures.representative` is the live-only
  maximum except for battery (registry or median); `readings` keeps eligible sources,
  with constants sorted last. Excluded sources remain in `sensors` and warnings.
- Four separate sensors are all named `gas gauge battery`. `HIDSensors.Reading.id`
  therefore includes the service index — name alone gave `ForEach` duplicate ids.
- An iPhone 18 Pro Max (`iPhone19,7`, iOS 27) report showed three gas-gauge readings
  at 38.7 °C and a fourth at 45.9 °C in one snapshot. Following the approved selective
  v1.5.1 adaptation, the battery representative is now the eligible battery-zone
  median (registry precedence retained). This is not a validated pack average.
  The hotter raw source remains visible in the zone list and hottest ranking;
  the Thermal page exposes spread/median and the report retains each raw index.
- That same report contained two `Charger VQ0u` and two `IQ0u` readings near
  14.5 V and 1.05–1.08 A at the report time, giving roughly 15 W. It does not
  cover the reported 45 W external-meter phase, so it cannot validate a new
  formula. The report now records one-minute raw electrical traces and ten-second
  persisted checkpoints. See `docs/ios27-device-validation.md` for the paired
  capture procedure.
- `Charger QQ0u` (usage 2) and `Charger WQ0u` (usage 3) are **unidentified**. They sit
  on the USB-C port, so they cannot be the wireless input; and `WQ0u` is not
  instantaneous power (it read 0.726 while `VQ0u × IQ0u` was 3.91 W). `ALS` has the
  same `Q`/`W` pair, so the letters are a general convention, not charger-specific.
  They stay out of every derived value.
- Enumerating **all** HID services needs `IOHIDEventSystemClientSetMatching(client, NULL)`.
  An empty matching dictionary matches nothing, which made the debug button look dead.
- `PMU tdie14`–`tdie17` appear in the service list but return NaN; they are skipped.

The selective v1.5.1 scope and validation are in
`docs/upstream-v1.5.1-adaptation.md`. `partialInputWatts` retains the unscaled input
product when cell watts exceed it by both 20% and 1.5 W. `inputWatts` is nil then,
so input integration, ratios and utilisation stop; compact readings explicitly
fall back to the battery. This detects contradictions, not all missing paths, and
never reconstructs complete 45 W input. Preserve the personal sign convention and
unknown-connection semantics. PD placeholder dimensions must not return via the
negotiated-profile/ceiling fallback after being removed from the menu.

`temperatureExclusions` is indexed raw evidence with typed reasons. The upstream
zero/tdev/charge-die heuristics are provisional, not calibrated on each model.
Same-rail junction evidence is indexed once per snapshot (duplicate warm junctions
are not lost by order). A connection that is unknown alone never counts as unplugged.
Thermal disclosure and report explain excluded values; never erase them or use
system thermal pressure to validate a temperature. App/heat map/widget/Activity/PiP
all consume the same representative battery temperature.

## Distribution

Releases ship an **unsigned** ipa. A signed one carries a provisioning profile, and
that profile contains the team ID, every developer certificate and **the UDID of
every registered device** — five of them, in the build checked. Never publish one.

Two things leak build paths into the binary and need two different fixes:

1. Swift writes absolute source paths through debug info and `#file` metadata →
   `-file-prefix-map $PWD=/MiniWatts` (and `-ffile-prefix-map` for C).
2. The linker records every object file's absolute path in the symbol table as
   `N_OSO` debug-map entries, in `__LINKEDIT` → `xcrun strip -S -x`.

`scripts/verify-clean.sh` checks all of it. Verify with a raw byte scan
(`grep -a "/Users/"`, or `nm -pa … | grep " OSO "`), **not** with `strings` and **not**
with Hopper: the paths live in `__LINKEDIT`, which Hopper's Strings view does not show,
so it reports clean while they are still there.

Also note that Xcode 26+ Debug builds put the app's code in `MiniWatts.debug.dylib`
and leave a Previews launcher stub as the main executable — inspecting the wrong file
makes every symbol look absent.

## Performance

An Instruments trace (Core Animation + Time Profiler, Release, device) says the
probes are not the cost:

- IOKit — 45 HID sensors plus the registry, every second — is **0.6 % of CPU**.
- SwiftUI/UIKit/QuartzCore rendering is ~31 %.
- Core Animation commits run at **66/s** for data that changes once a second, and
  take 7.9 % of wall time. Something is always animating.

`Color.mw` builds a **new** `UIColor` with a trait-resolution closure on every call,
and a dynamic `UIColor` compares by identity, so a `Color` produced by calling it in a
view body was a different value every evaluation. `Color.mwTemperature` did exactly
that, which is why `Backdrop`'s `.animation(_:value: glow)` restarted an 0.8 s
full-screen `plusLighter` animation every second on the Thermal tab for a temperature
that had not moved. Every palette entry is now a `static let`; keep it that way.

There is **no main-app `Info.plist` in the source tree** and there should not be one:
the app bundle is built entirely from `GENERATE_INFOPLIST_FILE` plus the
`INFOPLIST_KEY_*` build settings. (The WidgetKit extension does have its own plist,
because its required `NSExtension` dictionary cannot be expressed as one flat build
setting.) The main-app file used to exist for a single key,
`CADisableMinimumFrameDurationOnPhone`, which opts the app into 120 Hz for data that
changes once a second; with that gone the file held nothing, and Xcode dropped both it
and the `INFOPLIST_FILE` setting on the next build. Do not re-add it — put new keys in
`INFOPLIST_KEY_*` instead.

`PageScaffold` uses a `LazyVStack`. History puts up to sixty session panels through it.

The personal performance pass is described in `docs/performance-monitoring.md`.
`ChartDomain` reduces finite readings without intermediate arrays. Calculate a
chart's domain and series once per body, never inside each throttling mark.
The in-progress `SessionPowerChart` is equatable on samples/height, so one-second
totals need not rebuild a five-second recorded curve. `singletonPoints` counts
segments without allocating grouped copies of all points. Keep missing values,
explicit segment boundaries and singleton marks intact.

Recent sample/Activity/electrical traces retain immutable `MonitoringTrace`
values and are formatted on explicit export; the ten-second electrical checkpoint
is formatted on `ProblemReportRecorder`'s utility queue. Its sensor capture is one
ordered pass and preserves duplicate indices. Battery candidate copy only changes
when the actual three candidate levels change, not their sample timestamps.
PiP option didSets skip identical assignments and `attach` owns source layout.
No sampling, video frame or Live Activity cadence was reduced. These are source
optimizations, not a new on-device FPS/CPU/energy benchmark.

`ChargeStatusReadPolicy` stops the privileged charge-status request only after
`kIOReturnNotPrivileged`, retaining that error for this process. Do not cache
success or transient failures, and do not suppress other battery/adapter/HID reads.
This shared dependency is explicitly included in the WidgetKit target.

Already removed: `contentTransition(.numericText())` on every readout (it is opt-in
via `mwReadout(rolling:)` now, used only by the dial), and the heat map's 0.6 s
animation, which was retriggered every second on a `blur` + `plusLighter` layer.
The grid `Canvas` is `.drawingGroup()`-rasterised.

The dashboard ring now updates its arcs directly once per sample rather than animating
for 0.45 s of every second; its stroked-arc shadow was also removed. The fixed tick
marks are rasterised. This targets the main-screen scroll hitches without changing
sensor cadence. While the user scrolls the first page, a short-lived `CADisplayLink`
records callback intervals in the problem report. That is a main-run-loop cadence
proxy, **not** proof of rendered FPS or a promise of 120 Hz. Verify with a Release
Instruments Core Animation + Time Profiler run on iOS 27 before claiming that goal.
The `Backdrop`'s full-screen `plusLighter` glow remains a design choice.

## Monitoring controls UX

`docs/temperature-curves.md` describes the independent local 24-hour thermal
history. `TemperatureHistoryController` records existing probe frames about every
five seconds, whether charging or not, and checkpoints on a utility queue every
30 seconds/on pause. Never overwrite a failed load or join chart lines across
missing readings, pause or source changes, including between stored frames. Chart
preparation is off-main, visibility-gated and peak/valley-preserving; summaries and
selection use original observations, not reduced marks. This feature must not
change ActivityKit/PiP recovery or create a separate probe/background timer.

The island additions are documented in `docs/island-telemetry.md`. Cell-side
charging watts, system thermal pressure and observed charge gain (%) are separate
selectable metrics on all three island selectors. Gain is direct system percentage
points from the open session baseline, not Wh/capacity. Optional temperature arrows
require a source-stable minute; gaps/pause reset slopes but not the session baseline.
`IslandTelemetryTracker` runs on existing samples only. Keep its shared ActivityKit
payload optional and sample-identity checked; do not change AVKit recovery to apply
a display preference. Raw incomplete-input evidence remains unscaled.

The dashboard retains its dial and battery measurements first, followed by the
Live Activity and floating-monitor controls before charts and diagnostics. Runtime
states and primary actions stay visible; configuration, the SwiftUI-only preview,
long help and raw recovery details disclose on demand. Do not remount the real
AVKit carrier when a disclosure opens. While coordinated ActivityKit recovery
owns AVKit, mode/start/reset controls must explain that pause instead of offering
a no-op. The main PiP start attempt can be cancelled without waiting for its watchdog.

`SampleFreshness` classifies sample receipt only, not sensor accuracy: no first
sample, current (up to five seconds), delayed, or old (thirty seconds). Its periodic
clock is isolated to a small status row; it must not trigger chart or video rendering.
History totals are absent until a valid load finishes, and every history deletion
requires confirmation. Report progress distinguishes mark/preview/export operations.
See `docs/ux-monitoring.md` for the decision brief and device QA constraints.

## UI conventions

- English source copy. Sensor names stay raw (`Charger VQ0u`), with a human label
  above them when `SensorCatalog` recognises one.
- Follow the system appearance — every colour is defined for both schemes in
  `Theme.swift`. No `colorScheme` checks in view bodies.
- A missing reading renders as a muted dash or the words "no reading", never as 0.
- Nothing is claimed that the sandbox did not actually return. Panels say where their
  numbers come from and mark inferred values as inferred — charging holds are inferred
  from behaviour, and labelled that way.
- User-facing copy stays in the app's voice; selector-level detail belongs in Raw data.
