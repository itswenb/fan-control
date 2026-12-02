import Foundation

/// 在 XPC 接收线程记录风扇意图和防休眠心跳，缓存工作线程完成的状态。 / Track fan intent and sleep heartbeats at XPC arrival and cache completed worker status.
public final class LeaseHeartbeatInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    private var sleepHeartbeat: TimeInterval?
    private var fanIntentSequence: UInt64 = 0
    private var fanReply: HelperReply?
    private var fanReplyTime: TimeInterval = 0
    private var fanStatusRequestPending = false
    private var sleepReply: HelperReply?
    private var sleepReplyTime: TimeInterval = 0

    public init() {}
    public var isOpen: Bool { lock.withLock { open } }
    public func close() { lock.withLock { open = false } }
    /// 在进入串行工作队列前记录最新意图。 / Record the latest intent before entering the worker queue.
    public func recordFanIntent(_ sequence: UInt64) {
        lock.withLock { if open { fanIntentSequence = max(fanIntentSequence, sequence) } }
    }
    public func isCurrentFanIntent(_ sequence: UInt64) -> Bool {
        lock.withLock { open && fanIntentSequence == sequence }
    }
    public func recordSleepHeartbeat(at uptime: TimeInterval) {
        guard uptime.isFinite, uptime >= 0 else { return }
        lock.withLock {
            guard open else { return }
            sleepHeartbeat = max(sleepHeartbeat ?? uptime, uptime)
        }
    }
    public var latestSleepHeartbeat: TimeInterval? {
        lock.withLock { open ? sleepHeartbeat : nil }
    }

    /// 仅缓存最近完成的控制周期；Never present an indefinitely stalled worker as healthy.
    public func publishFanReply(_ reply: HelperReply, at uptime: TimeInterval) {
        lock.withLock {
            guard open, uptime.isFinite, uptime >= 0 else { return }
            fanReply = reply
            fanReplyTime = uptime
        }
    }

    public func invalidateFanReply() { lock.withLock { fanReply = nil } }

    /// 状态读取单飞，缓存过期不制造请求队列。 / Coalesce status refreshes without queueing behind blocked hardware.
    public func beginFanStatusRequest() -> Bool {
        lock.withLock {
            guard open, !fanStatusRequestPending else { return false }
            fanStatusRequestPending = true
            return true
        }
    }
    public func endFanStatusRequest() { lock.withLock { fanStatusRequestPending = false } }
    public func fanStatusReply(at uptime: TimeInterval) -> HelperReply? {
        lock.withLock {
            guard open, var reply = fanReply, uptime >= fanReplyTime else { return nil }
            let age = (reply.statusAge ?? 0) + uptime - fanReplyTime
            reply.statusAge = age
            if age > 3 { reply.stateUnavailable = true; reply.available = false }
            return reply
        }
    }

    /// 电源状态只来自已完成的检查；Power status expires if its worker stops progressing.
    public func publishSleepReply(_ reply: HelperReply, at uptime: TimeInterval) {
        lock.withLock {
            guard open, uptime.isFinite, uptime >= 0 else { return }
            sleepReply = reply
            sleepReplyTime = uptime
        }
    }

    public func invalidateSleepReply() { lock.withLock { sleepReply = nil } }

    public func recentSleepReply(at uptime: TimeInterval) -> HelperReply? {
        lock.withLock {
            guard open, uptime.isFinite, uptime >= sleepReplyTime, uptime - sleepReplyTime <= 15 else { return nil }
            return sleepReply
        }
    }
}
