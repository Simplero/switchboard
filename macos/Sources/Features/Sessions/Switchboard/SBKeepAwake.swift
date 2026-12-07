import Foundation
import IOKit.ps
import IOKit.pwr_mgt

/// Keeps this Mac from idle sleep while sessions on it work.
///
/// While a session on this Mac works (its agent's turn runs, or background shells, monitors or
/// agents of it still run), Switchboard holds a "prevent idle system sleep" power assertion
/// (`pmset -g assertions` shows it as "Switchboard: 3 sessions are working"). The display may
/// still sleep. It holds on 2 more minutes after the last work stops, so a gap between two turns
/// does not let the Mac sleep. On battery it lets go at 20% or less, so it never drains the
/// battery flat. Sessions on another machine do not count: that machine runs by itself.
/// On power (not battery) it always holds, also when nothing works, so the phone and om01 can
/// always reach this Mac's sessions (Calvin, 2026-12-06: "keep the Mac alive whenever stuff is
/// running, especially if it's on power"; that evening it idle-slept on power 2 minutes after the
/// last turn, and his phone lost the Mac's sessions for an hour).
/// Closing a MacBook's lid with no external display still sleeps it.
///
/// For checks: SWITCHBOARD_FAKE_BATTERY=15 makes this copy act as if it ran on battery at 15%.
@MainActor
final class SBKeepAwake {
    static let shared = SBKeepAwake()

    /// How long it holds on after the last session stopped working.
    nonisolated static let grace: Double = 120
    /// On battery at this charge or less: it never holds.
    nonisolated static let batteryFloor = 20

    struct Power: Equatable {
        var onBattery: Bool
        /// Charge in percent, nil when unknown (no battery).
        var percent: Int?
    }

    private var assertion: IOPMAssertionID = 0
    private var holding = false
    private var heldName = ""
    private var lastWorkAt: Double = 0
    private var lastCount = 0
    /// The count the last scan gave.
    private var current = 0
    private var power: Power?
    private var powerAt: Double = 0
    private var watching = false

    private init() {}

    /// Hold or release for this many working sessions on this Mac. Called on each scan.
    func update(working n: Int) {
        let t = Date().timeIntervalSince1970
        watchPower()
        current = n
        if n > 0 { lastWorkAt = t; lastCount = n }
        if power == nil || t - powerAt > 60 { power = Self.readPower(); powerAt = t }
        let hold = Self.shouldHold(working: n, sinceLastWork: t - lastWorkAt, power: power ?? Power(onBattery: false, percent: nil))
        guard hold else { release(); return }
        let onPower = !(power?.onBattery ?? false)
        let name = n > 0
            ? "Switchboard: \(n == 1 ? "1 session is" : "\(n) sessions are") working"
            : onPower && t - lastWorkAt >= Self.grace
                ? "Switchboard: on power, so the phone can reach this Mac"
                : "Switchboard: \(lastCount == 1 ? "a session" : "sessions") worked less than 2 minutes ago"
        hold_(name)
    }

    /// The rule, apart from the clock and the machine: on power, always. On battery: something
    /// works now, or worked less than `grace` seconds ago, and the charge is above `batteryFloor`.
    nonisolated static func shouldHold(working n: Int, sinceLastWork: Double, power: Power) -> Bool {
        if !power.onBattery { return true }
        guard n > 0 || sinceLastWork < grace else { return false }
        if power.onBattery, let p = power.percent, p <= batteryFloor { return false }
        return true
    }

    private func hold_(_ name: String) {
        if holding {
            if name != heldName {
                IOPMAssertionSetProperty(assertion, kIOPMAssertionNameKey as CFString, name as CFString)
                heldName = name
            }
            return
        }
        var id: IOPMAssertionID = 0
        let r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                            IOPMAssertionLevel(kIOPMAssertionLevelOn), name as CFString, &id)
        guard r == kIOReturnSuccess else { return }
        assertion = id
        holding = true
        heldName = name
    }

    private func release() {
        guard holding else { return }
        IOPMAssertionRelease(assertion)
        holding = false
        heldName = ""
        assertion = 0
    }

    /// A change of power source or charge: read it again now, not at the next minute.
    private func watchPower() {
        guard !watching else { return }
        watching = true
        guard ProcessInfo.processInfo.environment["SWITCHBOARD_FAKE_BATTERY"] == nil,
              let src = IOPSNotificationCreateRunLoopSource({ _ in
                  Task { @MainActor in SBKeepAwake.shared.powerChanged() }
              }, nil)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
    }

    private func powerChanged() {
        power = Self.readPower()
        powerAt = Date().timeIntervalSince1970
        update(working: current)
    }

    nonisolated static func readPower() -> Power {
        if let fake = ProcessInfo.processInfo.environment["SWITCHBOARD_FAKE_BATTERY"], let p = Int(fake) {
            return Power(onBattery: true, percent: p)
        }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return Power(onBattery: false, percent: nil) }
        let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        let onBattery = type == kIOPMBatteryPowerKey
        var percent: Int?
        let list = (IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as [CFTypeRef]?) ?? []
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            percent = cur * 100 / max
        }
        return Power(onBattery: onBattery, percent: percent)
    }
}
