import Foundation
import IOKit.pwr_mgt

struct IdleSleepAssertion: Sendable {
    let acquire: @MainActor @Sendable () throws -> UInt32
    let release: @MainActor @Sendable (UInt32) throws -> Void

    static let system = Self(
        acquire: {
            var id = IOPMAssertionID(kIOPMNullAssertionID)
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Fan Control: Keep Awake" as CFString, &id
            )
            guard result == kIOReturnSuccess else { throw NSError(domain: NSMachErrorDomain, code: Int(result)) }
            return id
        },
        release: { id in
            let result = IOPMAssertionRelease(id)
            guard result == kIOReturnSuccess else { throw NSError(domain: NSMachErrorDomain, code: Int(result)) }
        }
    )
}
