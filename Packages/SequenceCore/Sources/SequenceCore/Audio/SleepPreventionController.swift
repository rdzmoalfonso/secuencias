import Foundation

#if os(macOS)
import IOKit.pwr_mgt
#endif

/// Contrato para impedir que el equipo entre en reposo mientras haya un setlist en modo en vivo (R3).
public protocol SleepPreventing: AnyObject, Sendable {
    var isPreventingSleep: Bool { get }
    func setPreventSleep(_ enabled: Bool, reason: String)
}

/// Implementación nativa para macOS (y compatible con compilación iPadOS) que mantiene la Mac
/// despierta y con alta prioridad de latencia mientras el modo en vivo está activo (R3).
public final class SystemSleepPreventionController: SleepPreventing, @unchecked Sendable {
    private let lock = NSLock()
    private var active = false
    private var processActivityToken: NSObjectProtocol?
    #if os(macOS)
    private var pmAssertionID: IOPMAssertionID = 0
    private var hasPMAssertion = false
    #endif

    public init() {}

    deinit {
        setPreventSleep(false, reason: "Cierre de controlador de reposo")
    }

    public var isPreventingSleep: Bool {
        lock.withLock { active }
    }

    public func setPreventSleep(_ enabled: Bool, reason: String = "Setlist activo en modo en vivo") {
        lock.withLock {
            guard enabled != active else { return }

            if enabled {
                #if os(macOS)
                processActivityToken = ProcessInfo.processInfo.beginActivity(
                    options: [
                        .idleSystemSleepDisabled,
                        .idleDisplaySleepDisabled,
                        .latencyCritical,
                        .userInitiated
                    ],
                    reason: reason
                )

                var assertionID: IOPMAssertionID = 0
                let status = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    reason as CFString,
                    &assertionID
                )
                if status == kIOReturnSuccess {
                    pmAssertionID = assertionID
                    hasPMAssertion = true
                }
                #else
                processActivityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.latencyCritical, .userInitiated],
                    reason: reason
                )
                #endif
                active = true
            } else {
                if let token = processActivityToken {
                    ProcessInfo.processInfo.endActivity(token)
                    processActivityToken = nil
                }
                #if os(macOS)
                if hasPMAssertion {
                    IOPMAssertionRelease(pmAssertionID)
                    pmAssertionID = 0
                    hasPMAssertion = false
                }
                #endif
                active = false
            }
        }
    }
}

/// Controlador determinista de prevención de reposo para pruebas automáticas.
public final class MockSleepPreventionController: SleepPreventing, @unchecked Sendable {
    private let lock = NSLock()
    private var active = false
    private var activationCount = 0
    private var deactivationCount = 0
    private var lastReason: String?

    public init() {}

    public var isPreventingSleep: Bool {
        lock.withLock { active }
    }

    public var stats: (activations: Int, deactivations: Int, lastReason: String?) {
        lock.withLock { (activationCount, deactivationCount, lastReason) }
    }

    public func setPreventSleep(_ enabled: Bool, reason: String) {
        lock.withLock {
            guard enabled != active else { return }
            active = enabled
            lastReason = reason
            if enabled {
                activationCount += 1
            } else {
                deactivationCount += 1
            }
        }
    }
}
