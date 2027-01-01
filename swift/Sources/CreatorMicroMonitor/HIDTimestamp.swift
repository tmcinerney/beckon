import Foundation

/// IOHID uses IOHIDValueGetTimeStamp (Mach absolute ticks). Both that clock
/// and ContactTimer's systemUptime pause during sleep. Keep one per device.
struct HIDTimestamp {
    private let numerator: UInt64
    private let divisor: UInt64
    private var last: Int

    init() {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        self.init(startedAt: Int(ProcessInfo.processInfo.systemUptime * 1_000),
                  numerator: timebase.numer, denominator: timebase.denom)
    }

    init(startedAt: Int, numerator: UInt32, denominator: UInt32) {
        self.last = startedAt
        self.numerator = UInt64(numerator)
        self.divisor = UInt64(denominator) * 1_000_000
    }

    mutating func milliseconds(_ ticks: UInt64, receivedAt now: Int) -> Int {
        // Older HID interfaces can supply zero. Reject timestamps outside
        // this device's observed interval and keep receipt time as a fallback.
        let scaled = ticks.multipliedFullWidth(by: numerator)
        if ticks != 0, numerator != 0, divisor != 0, scaled.high < divisor,
           let arrival = Int(exactly: divisor.dividingFullWidth(scaled).quotient),
           arrival >= last, arrival <= now {
            last = arrival
        } else {
            last = max(last, now)
        }
        return last
    }
}
