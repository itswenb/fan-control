import Foundation
import IOKit
import IOKit.pwr_mgt

/// 在硬件工作线程之外记录电源状态。 / Record power transitions outside the hardware worker.
final class FanPowerObserver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.itswenb.fancontrol.fan-power")
    private let lock = NSLock()
    private var sleepEpoch: UInt64 = 0
    private var sleeping = false
    private var handledEpoch: UInt64 = 0
    private var registered = false
    private var connection: io_connect_t = 0
    private var notificationPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var onChange: (@Sendable () async -> Void)?

    var isRegistered: Bool { lock.withLock { registered } }
    var canWrite: Bool { lock.withLock { !sleeping && handledEpoch == sleepEpoch } }
    var state: (epoch: UInt64, sleeping: Bool) { lock.withLock { (sleepEpoch, sleeping) } }

    func acknowledgeTransition(epoch: UInt64) { lock.withLock { handledEpoch = epoch } }

    /// 注册 Helper 进程生命周期内的观察器。 / Register the observer for the lifetime of the helper process.
    func start(onChange: @escaping @Sendable () async -> Void) {
        queue.sync {
            self.onChange = onChange
            connection = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(), &notificationPort, { context, _, message, argument in
                guard let context else { return }
                let observer = Unmanaged<FanPowerObserver>.fromOpaque(context).takeUnretainedValue()
                observer.handle(message, token: Int(bitPattern: argument))
            }, &notifier)
            guard connection != 0, let notificationPort else { return }
            lock.withLock { registered = true }
            IONotificationPortSetDispatchQueue(notificationPort, queue)
        }
    }

    private func handle(_ message: UInt32, token: Int) {
        // IOMessage.h 使用 Swift 无法导入的函数式宏。
        switch message {
        case 0xE000_0270: // kIOMessageCanSystemSleep
            IOAllowPowerChange(connection, token)
        case 0xE000_0280: // kIOMessageSystemWillSleep
            lock.withLock { sleepEpoch &+= 1; sleeping = true }
            let acknowledgement = SleepAcknowledgement(connection: connection, token: token)
            // SMC 阻塞时也要及时确认系统睡眠请求。
            queue.asyncAfter(deadline: .now() + 1) { acknowledgement.send() }
            Task { await onChange?(); acknowledgement.send() }
        case 0xE000_0300: // kIOMessageSystemHasPoweredOn
            lock.withLock { sleeping = false }
            Task { await onChange?() }
        default: break
        }
    }
}

private final class SleepAcknowledgement: @unchecked Sendable {
    private let lock = NSLock()
    private let connection: io_connect_t
    private let token: Int
    private var sent = false

    init(connection: io_connect_t, token: Int) {
        self.connection = connection; self.token = token
    }

    func send() {
        let shouldSend = lock.withLock {
            guard !sent else { return false }
            sent = true
            return true
        }
        if shouldSend { IOAllowPowerChange(connection, token) }
    }
}
