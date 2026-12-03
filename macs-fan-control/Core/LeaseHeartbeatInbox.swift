import Foundation

/// 在 XPC 接收线程记录风扇意图和防休眠心跳，缓存工作线程完成的状态。 / Track fan intent and sleep heartbeats at XPC arrival and cache completed worker status.
public final class LeaseHeartbeatInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    private var sleepHeartbeat: TimeInterval?
    private var fanIntentSequence: UInt64 = 0
    private var fanCommand: FanCommandReceipt?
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

    /// 保存此连接最近完成的命令。 / Keep the last completed command for this connection.
    public func completeFanCommand(_ result: FanCommandReceipt) {
        lock.withLock {
            guard open, fanCommand.map({ $0.sequence < result.sequence }) ?? true else { return }
            fanCommand = result
        }
    }
    public var lastFanCommand: FanCommandReceipt? { lock.withLock { open ? fanCommand : nil } }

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

/// 只读取控制线程已发布的状态。 / Read only state already published by the control worker.
public final class FanStatusCache: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: (reply: HelperReply, uptime: TimeInterval)?

    public init() {}

    public func publish(_ reply: HelperReply, at uptime: TimeInterval) {
        lock.withLock { snapshot = (reply, uptime) }
    }

    public func reply(for client: UUID, at uptime: TimeInterval) -> HelperReply {
        guard let snapshot = lock.withLock({ snapshot }) else {
            var unavailable = HelperReply(available: false)
            unavailable.stateUnavailable = true
            return unavailable
        }
        var reply = snapshot.reply
        let age = max(0, uptime - snapshot.uptime)
        reply.statusAge = age
        reply.ownsSession = reply.status?.owner == client
        reply.ownsIntent = reply.status?.intentOwner == client
        if let owner = reply.status?.owner ?? reply.status?.intentOwner, owner != client { reply.available = false }
        if age > 3 { reply.stateUnavailable = true; reply.available = false }
        return reply
    }
}
