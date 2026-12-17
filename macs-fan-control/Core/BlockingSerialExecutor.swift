import Foundation

/// 按轮次起点安排串行采样，慢读后留出间隔，不追赶积压的轮次。 / Pace serial samples from their start and skip missed ticks.
public enum FanSamplingCadence: TimeInterval, Sendable {
    case control = 1
    case monitoring = 2
    case background = 10

    public func delay(after elapsed: TimeInterval) -> TimeInterval {
        max(0.2, rawValue - max(0, elapsed))
    }
}

/// 将同步硬件调用限制在独立串行队列，避免占用 Swift 协作线程。 / Isolate synchronous hardware calls on a serial dispatch queue.
public final class BlockingSerialExecutor: SerialExecutor, @unchecked Sendable {
    private let queue: DispatchQueue

    public init(label: String) { queue = DispatchQueue(label: label, qos: .userInitiated) }

    public func enqueue(_ job: consuming ExecutorJob) {
        let unownedJob = UnownedJob(job)
        queue.async { unownedJob.runSynchronously(on: self.asUnownedSerialExecutor()) }
    }
}
