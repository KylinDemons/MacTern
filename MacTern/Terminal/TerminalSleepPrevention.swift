import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import notify

@MainActor
final class TerminalSleepPrevention {
    enum Mode: String, CaseIterable, Identifiable {
        case off, always, externalPower

        var id: Self { self }

        var title: String {
            switch self {
            case .off: String(localized: "Off")
            case .always: String(localized: "Always")
            case .externalPower: String(localized: "Only When Connected to External Power")
            }
        }
    }

    var mode: Mode {
        didSet { update() }
    }

    var hasActiveTerminal = false {
        didSet {
            if hasActiveTerminal != oldValue { update() }
        }
    }

    private var assertionID: IOPMAssertionID?
    private var powerSourceNotification: Int32?

    init(mode: Mode) {
        self.mode = mode
    }

    deinit {
        if let assertionID { IOPMAssertionRelease(assertionID) }
        if let powerSourceNotification { notify_cancel(powerSourceNotification) }
    }

    private func update() {
        let needsPowerSource = hasActiveTerminal && mode == .externalPower
        if needsPowerSource {
            observePowerSource()
        } else if let powerSourceNotification {
            notify_cancel(powerSourceNotification)
            self.powerSourceNotification = nil
        }

        if hasActiveTerminal && (mode == .always || (needsPowerSource && Self.isOnExternalPower)) {
            guard assertionID == nil else { return }
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "MacTern: Active Terminal Sessions" as CFString, &id
            )
            if result == kIOReturnSuccess { assertionID = id }
        } else if let assertionID {
            IOPMAssertionRelease(assertionID)
            self.assertionID = nil
        }
    }

    private func observePowerSource() {
        guard powerSourceNotification == nil else { return }
        var token: Int32 = 0
        let result = notify_register_dispatch(kIOPSNotifyPowerSource, &token, DispatchQueue.main) { [weak self] _ in
            self?.update()
        }
        if result == NOTIFY_STATUS_OK { powerSourceNotification = token }
    }

    private static var isOnExternalPower: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return false }
        return IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPMACPowerKey
    }
}
