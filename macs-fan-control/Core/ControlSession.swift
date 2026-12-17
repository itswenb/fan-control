import Foundation

/// 由独立服务在单一执行器中调用。所有写入、确认和租约回收均发生在服务端。
public protocol FanControlDriver: AnyObject {
    func controlSnapshot(temperatureSources: [ControlTemperatureSource]) throws -> HardwareSnapshot
    func setTarget(fanID: String, rpm: Double) throws
    func setTarget(fanID: String, rpm: Double, beforeWrite: () throws -> Void) throws
    func restoreAutomatic(fanID: String) throws
}

public extension FanControlDriver {
    func setTarget(fanID: String, rpm: Double, beforeWrite: () throws -> Void) throws {
        try beforeWrite()
        try setTarget(fanID: fanID, rpm: rpm)
    }
}

public protocol ControlJournal: AnyObject {
    func load() throws -> Set<String>
    func save(_ fans: Set<String>) throws
}

public enum RecoveryReason: String, Codable, Sendable {
    case requested, samplingInterrupted, postWriteStale, disconnected, serviceRestarted, thermalEmergency, controlFailure, sleeping

    public var permitsAutomaticResume: Bool {
        switch self {
        case .samplingInterrupted, .postWriteStale, .disconnected, .sleeping: true
        case .requested, .serviceRestarted, .thermalEmergency, .controlFailure: false
        }
    }
}

public struct SessionStatus: Codable, Sendable {
    public var owner: UUID?
    public var policies: [FanPolicy]
    public var pendingRecovery: [String]
    public var message: String?
    public var recoveryBlocked: Bool
    public var recoveryReason: RecoveryReason?
    public var intentOwner: UUID?
    public var desiredPolicies: [FanPolicy]?
    public init(owner: UUID?, policies: [FanPolicy], pendingRecovery: [String], message: String?, recoveryBlocked: Bool = false,
                recoveryReason: RecoveryReason? = nil, intentOwner: UUID? = nil, desiredPolicies: [FanPolicy]? = nil) {
        self.owner = owner; self.policies = policies; self.pendingRecovery = pendingRecovery; self.message = message
        self.recoveryBlocked = recoveryBlocked
        self.recoveryReason = recoveryReason
        self.intentOwner = intentOwner; self.desiredPolicies = desiredPolicies
    }
}

public enum SessionError: Error, LocalizedError {
    case busy, recoveryRequired, externallyControlled, notOwner, readingsNotReady, confirmedWriteStale, controlSampleExpired
    public var isSamplingDelay: Bool {
        switch self {
        case .readingsNotReady, .confirmedWriteStale, .controlSampleExpired: true
        default: false
        }
    }
    public var errorDescription: String? {
        switch self {
        case .busy: "另一个会话正在控制风扇。"
        case .recoveryRequired: "上次控制尚未确认恢复，暂时不能应用新策略。"
        case .externallyControlled: "风扇正在被其他控制器接管，或模式无法确认。请先恢复系统自动。"
        case .notOwner: "当前连接不是风扇控制会话的所有者。"
        case .readingsNotReady: "控制服务尚未读到有效温度，未写入风扇策略。"
        case .confirmedWriteStale: "风扇写入已确认，但温度已过期；等待系统自动确认后使用新读数重试。"
        case .controlSampleExpired: "温度样本在写入前已过期；等待系统自动确认后使用新读数重试。"
        }
    }
}

private struct ExpiredControlSample: Error {
    let wroteInCycle: Bool
    var sessionError: SessionError { wroteInCycle ? .confirmedWriteStale : .controlSampleExpired }
    var recoveryReason: RecoveryReason { wroteInCycle ? .postWriteStale : .samplingInterrupted }
}
private struct ExternalFanTakeover: Error { let fans: Set<String> }

public final class ControlSession {
    private let driver: any FanControlDriver
    private let journal: any ControlJournal
    private let clock: () -> Date
    private let uptimeClock: () -> TimeInterval
    private var owner: UUID?
    private var policies: [FanPolicy] = []
    private var temperatureSources: [ControlTemperatureSource] = []
    private var pending = Set<String>()
    private var touched = Set<String>()
    private var ramps: [String: RampState] = [:]
    private var confirmedTargets: [String: Double] = [:]
    private struct Intent {
        var client: UUID
        var policies: [FanPolicy]
        var sources: [ControlTemperatureSource]
    }
    private var intent: Intent?
    private var resumeAttempts = 0
    private var nextResume: TimeInterval = 0
    public private(set) var lastSnapshot: HardwareSnapshot?
    private var message: String?
    private var recoveryReason: RecoveryReason?
    private var retriesRemaining = 0
    private var journalFailure = false
    private var removalOwner: UUID?
    private var samplingFallback = false
    private var missingFeedbackCycles = 0
    private var sleeping = false
    public var preparingRemoval: Bool { removalOwner != nil }
    public var suspendedForSleep: Bool { sleeping }
    public var status: SessionStatus {
        SessionStatus(owner: owner, policies: policies, pendingRecovery: pending.sorted(), message: message,
                      recoveryBlocked: !pending.isEmpty || journalFailure, recoveryReason: recoveryReason,
                      intentOwner: intent?.client, desiredPolicies: intent?.policies)
    }

    public init(driver: any FanControlDriver, journal: any ControlJournal, clock: @escaping () -> Date = Date.init,
                uptimeClock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) throws {
        self.driver = driver; self.journal = journal; self.clock = clock; self.uptimeClock = uptimeClock
        touched = try journal.load()
        if !touched.isEmpty { recover(reason: "控制服务重新启动，恢复上次接管的风扇。", cause: .serviceRestarted) }
    }

    public func apply(_ requested: [FanPolicy], temperatureSources: [ControlTemperatureSource] = [],
                      client: UUID, uptime: TimeInterval, now: Date, ownerConnected: () -> Bool = { true }) throws {
        guard !sleeping else { throw SessionError.readingsNotReady }
        guard intent == nil || intent?.client == client else { throw SessionError.busy }
        let started = uptimeClock()
        do {
            try applyOnce(requested, temperatureSources: temperatureSources, client: client, uptime: uptime,
                          now: now, ownerConnected: ownerConnected)
            guard ownerConnected() else { disconnected(client: client); throw SessionError.notOwner }
            intent = requested.contains(where: { $0.mode != .automatic })
                ? Intent(client: client, policies: requested, sources: temperatureSources) : nil
            resumeAttempts = 0; nextResume = 0
        } catch {
            if ownerConnected(), Self.isSamplingDelay(error) {
                intent = Intent(client: client, policies: requested, sources: temperatureSources)
                message = error.localizedDescription
                scheduleResume(at: uptime + max(0, uptimeClock() - started))
            }
            throw error
        }
    }

    private static func isSamplingDelay(_ error: any Error) -> Bool {
        (error as? SessionError)?.isSamplingDelay == true
    }

    private func scheduleResume(at uptime: TimeInterval) {
        nextResume = uptime + min(30, pow(2, Double(min(resumeAttempts, 5))))
        resumeAttempts += 1
    }

    private func resumeIntent(uptime: TimeInterval, now: Date, ownerConnected: () -> Bool) {
        guard let desired = intent, uptime >= nextResume else { return }
        let started = uptimeClock()
        do {
            try applyOnce(desired.policies, temperatureSources: desired.sources, client: desired.client,
                          uptime: uptime, now: now, ownerConnected: ownerConnected)
            guard ownerConnected() else { disconnected(client: desired.client); throw SessionError.notOwner }
            resumeAttempts = 0; nextResume = 0
        } catch {
            if ownerConnected(), Self.isSamplingDelay(error) {
                message = error.localizedDescription
                scheduleResume(at: uptime + max(0, uptimeClock() - started))
            } else {
                intent = nil
                if recoveryReason?.permitsAutomaticResume == true { recoveryReason = .controlFailure }
                if owner != nil && pending.isEmpty && !journalFailure {
                    recover(reason: error.localizedDescription)
                } else { message = error.localizedDescription }
            }
        }
    }

    private func applyOnce(_ requested: [FanPolicy], temperatureSources: [ControlTemperatureSource],
                           client: UUID, uptime: TimeInterval, now: Date, ownerConnected: () -> Bool) throws {
        guard ownerConnected() else { throw SessionError.notOwner }
        guard removalOwner == nil else { throw SessionError.busy }
        guard owner == nil || owner == client else { throw SessionError.busy }
        guard pending.isEmpty, !journalFailure else { throw SessionError.recoveryRequired }
        try ControlTemperatureSource.validate(temperatureSources, for: requested)
        let snapshot: HardwareSnapshot
        do { snapshot = try driver.controlSnapshot(temperatureSources: temperatureSources) }
        catch ControlError.samplingInterrupted, ControlError.temperatureReadInterrupted { throw SessionError.readingsNotReady }
        lastSnapshot = snapshot
        guard ownerConnected() else { throw SessionError.notOwner }
        for policy in requested where policy.mode != .automatic && !touched.contains(policy.fanID) {
            if let fan = snapshot.fans.first(where: { $0.id == policy.fanID }), fan.mode == nil {
                throw SessionError.readingsNotReady
            }
        }
        do { try PolicyValidator.validate(requested, in: snapshot, at: max(now, snapshot.timestamp)) }
        catch ControlError.staleSensor {
            // 此处尚未取得会话；取得会话后的样本过期需先确认安全恢复。
            throw SessionError.readingsNotReady
        }
        do { try verifyOwnership(in: snapshot) }
        catch let takeover as ExternalFanTakeover {
            recoverWithoutTakingOver(takeover.fans)
            throw SessionError.externallyControlled
        }
        for policy in requested where !touched.contains(policy.fanID) {
            guard snapshot.fans.first(where: { $0.id == policy.fanID })?.mode == .automatic else { throw SessionError.externallyControlled }
        }
        let toControl = Set(requested.filter { $0.mode != .automatic }.map(\.fanID))
        // 在第一次写入前持久化完整恢复集合，防止第二只风扇失败或进程中途终止。
        let recoverySet = touched.union(toControl)
        try journal.save(recoverySet)
        touched = recoverySet
        owner = client
        policies = requested
        self.temperatureSources = temperatureSources
        ramps = [:]
        confirmedTargets = [:]
        message = nil
        recoveryReason = nil
        samplingFallback = false
        missingFeedbackCycles = 0
        do {
            for id in touched.subtracting(toControl) {
                guard ownerConnected() else { throw SessionError.notOwner }
                try driver.restoreAutomatic(fanID: id)
            }
            touched = toControl
            try update(snapshot: snapshot, now: now, ownerConnected: ownerConnected)
            try journal.save(touched)
            if touched.isEmpty { owner = nil; policies = []; self.temperatureSources = [] }
        } catch let expired as ExpiredControlSample {
            touched = recoverySet
            recover(reason: expired.sessionError.localizedDescription, cause: expired.recoveryReason)
            throw expired.sessionError
        } catch {
            // 包含本次所有可能触达的风扇，不能只回滚最后一次成功写入。
            touched = recoverySet
            recover(reason: error.localizedDescription)
            throw error
        }
    }

    public func tick(uptime: TimeInterval, now: Date, thermalEmergency: Bool = false,
                     ownerConnected: () -> Bool = { true }) {
        if thermalEmergency && (owner != nil || intent != nil) {
            intent = nil
            if pending.isEmpty && !journalFailure {
                recover(reason: "系统热压力过高，恢复系统控制。", cause: .thermalEmergency)
                return
            }
            // 已在恢复时保留剩余重试次数，但禁止恢复后重新应用旧策略。
            if recoveryReason?.permitsAutomaticResume == true { recoveryReason = .thermalEmergency }
        }
        if (owner != nil || intent != nil) && !ownerConnected() {
            intent = nil
            if pending.isEmpty && !journalFailure {
                if let owner { disconnected(client: owner) }
                return
            }
        }
        if !pending.isEmpty || journalFailure {
            if retriesRemaining > 0 { retriesRemaining -= 1; retryRecovery() }
            return
        }
        guard !sleeping else { return }
        guard owner != nil else {
            resumeIntent(uptime: uptime, now: now, ownerConnected: ownerConnected)
            return
        }
        let started = uptimeClock()
        defer {
            if intent != nil, owner == nil, nextResume == 0 { scheduleResume(at: uptime + max(0, uptimeClock() - started)) }
        }
        var lastSnapshot: HardwareSnapshot?
        do {
            // 定时任务的调度间隔不能证明硬件或采样失效。延迟后读取当前状态，
            // 再验证温度新鲜度及控制权，避免健康会话先恢复自动再重新应用策略。
            let snapshot = try driver.controlSnapshot(temperatureSources: temperatureSources)
            lastSnapshot = snapshot
            self.lastSnapshot = snapshot
            guard ownerConnected() else { throw SessionError.notOwner }
            try verifyOwnership(in: snapshot)
            try validateControlSample(policies, in: snapshot, at: max(now, snapshot.timestamp, clock()), wroteInCycle: false)
            do {
                try update(snapshot: snapshot, now: now, ownerConnected: ownerConnected)
            } catch let expired as ExpiredControlSample where expired.wroteInCycle && !targetsAtMaximum(in: snapshot) {
                // 已确认的慢写可能耗尽另一只风扇的采样预算。只补采一次，绝不重放旧目标。
                guard ownerConnected() else { throw SessionError.notOwner }
                let fresh = try driver.controlSnapshot(temperatureSources: temperatureSources)
                guard ownerConnected() else { throw SessionError.notOwner }
                lastSnapshot = fresh
                self.lastSnapshot = fresh
                try verifyOwnership(in: fresh)
                try validateControlSample(policies, in: fresh, at: max(now, fresh.timestamp, clock()), wroteInCycle: true)
                try update(snapshot: fresh, now: now, ownerConnected: ownerConnected, alreadyWrote: true)
            }
            if samplingFallback || missingFeedbackCycles > 0 {
                samplingFallback = false; message = nil
            }
            missingFeedbackCycles = 0
            if let desired = intent, desired.policies != policies || desired.sources != temperatureSources {
                resumeIntent(uptime: uptime + max(0, uptimeClock() - started), now: clock(), ownerConnected: ownerConnected)
            }
        } catch let expired as ExpiredControlSample {
            do {
                if let lastSnapshot, try allFansConfirmedMaximum(in: lastSnapshot, ownerConnected: ownerConnected) {
                    missingFeedbackCycles = 0
                    samplingFallback = true
                    message = "温度已过期，风扇保持全速；等待新读数。"
                } else {
                    recover(reason: expired.sessionError.localizedDescription, cause: expired.recoveryReason)
                }
            } catch let takeover as ExternalFanTakeover {
                recoverWithoutTakingOver(takeover.fans)
            } catch SessionError.readingsNotReady {
                unavailableControlFeedback()
            } catch SessionError.externallyControlled {
                recover(reason: SessionError.externallyControlled.localizedDescription)
            } catch SessionError.notOwner {
                recover(reason: "客户端连接中断，恢复系统自动。", cause: .disconnected)
            } catch {
                recover(reason: expired.sessionError.localizedDescription, cause: expired.recoveryReason)
            }
        } catch let takeover as ExternalFanTakeover {
            recoverWithoutTakingOver(takeover.fans)
        } catch SessionError.readingsNotReady {
            unavailableControlFeedback()
        } catch SessionError.notOwner {
            recover(reason: "客户端连接中断，恢复系统自动。", cause: .disconnected)
        } catch ControlError.temperatureReadInterrupted {
            releaseAfterReadInterruption(reason: ControlError.temperatureReadInterrupted.localizedDescription,
                                         cause: .samplingInterrupted, ownerConnected: ownerConnected)
        } catch ControlError.samplingInterrupted {
            guard policies.contains(where: { $0.mode == .sensor }) else {
                recover(reason: ControlError.samplingInterrupted.localizedDescription, cause: .samplingInterrupted)
                return
            }
            do { try holdMaximumForDelayedSampling(ownerConnected: ownerConnected) }
            catch let takeover as ExternalFanTakeover { recoverWithoutTakingOver(takeover.fans) }
            catch SessionError.readingsNotReady { unavailableControlFeedback() }
            catch SessionError.notOwner { recover(reason: "客户端连接中断，恢复系统自动。", cause: .disconnected) }
            catch ControlError.samplingInterrupted {
                let cause: RecoveryReason = ownerConnected() ? .samplingInterrupted : .disconnected
                recover(reason: "温度采样延迟且全速保护未确认，恢复系统自动。", cause: cause)
            }
            catch { recover(reason: "温度采样延迟且全速保护未确认：\(error.localizedDescription)") }
        } catch { recover(reason: error.localizedDescription) }
    }

    public func release(client: UUID) throws {
        guard intent == nil || intent?.client == client else { throw SessionError.notOwner }
        guard owner == nil || owner == client || !pending.isEmpty || journalFailure else { throw SessionError.notOwner }
        intent = nil; nextResume = 0; resumeAttempts = 0
        recover(reason: "已请求恢复系统自动。", cause: .requested)
        guard pending.isEmpty, !journalFailure else { throw SessionError.recoveryRequired }
    }

    /// 睡眠期间交还风扇，保留当前连接的策略意图。 / Release the fans during sleep while retaining the current connection's intent.
    public func prepareForSleep() {
        guard !sleeping else { return }
        sleeping = true
        guard owner != nil, pending.isEmpty, !journalFailure else { return }
        releaseAfterReadInterruption(reason: "系统睡眠，风扇暂时交由系统控制。", cause: .sleeping)
    }

    /// 中断时先检查是否被外部接管，再交还仍由本会话管理的风扇。 / Check ownership before releasing fans after an interruption.
    private func releaseAfterReadInterruption(reason: String, cause: RecoveryReason, ownerConnected: () -> Bool = { true }) {
        do {
            try verifyOwnership(in: driver.controlSnapshot(temperatureSources: []))
        } catch let takeover as ExternalFanTakeover {
            recoverWithoutTakingOver(takeover.fans)
            return
        } catch {
            // 反馈缺失时仍交还恢复日志记录的风扇，以免遗留手动模式。
        }
        guard ownerConnected() else {
            recover(reason: "控制请求已取消，恢复系统自动。", cause: .disconnected)
            return
        }
        recover(reason: reason, cause: cause)
    }

    /// 唤醒后由正常控制周期重新验证硬件。 / Revalidate the hardware on the normal control cycle after wake.
    public func wakeFromSleep() {
        guard sleeping else { return }
        sleeping = false
        if intent != nil { nextResume = 0; resumeAttempts = 0 }
    }

    public func disconnected(client: UUID) {
        if intent?.client == client { intent = nil; nextResume = 0; resumeAttempts = 0 }
        // 保留正在处理的故障与恢复预算；Preserve the current recovery cause and retry budget.
        if owner == client, pending.isEmpty, !journalFailure {
            recover(reason: "客户端连接中断，恢复系统自动。", cause: .disconnected)
        }
        if removalOwner == client { removalOwner = nil }
    }

    public func prepareRemoval(client: UUID) throws {
        guard removalOwner == nil || removalOwner == client else { throw SessionError.busy }
        try release(client: client)
        removalOwner = client
    }

    public func cancelRemoval(client: UUID) throws {
        guard removalOwner == client else { throw SessionError.notOwner }
        removalOwner = nil
    }

    private func update(snapshot: HardwareSnapshot, now: Date, ownerConnected: () -> Bool, alreadyWrote: Bool = false) throws {
        var wroteInCycle = alreadyWrote
        for policy in policies where policy.mode != .automatic {
            guard let fan = snapshot.fans.first(where: { $0.id == policy.fanID }) else { throw ControlError.missingFan }
            func checkBeforeWrite() throws {
                guard ownerConnected() else { throw SessionError.notOwner }
                let current = max(now, snapshot.timestamp, clock())
                try validateControlSample([policy], in: snapshot, at: current, wroteInCycle: wroteInCycle)
                if fan.controlSampledAt != nil, !fan.isControlFresh(at: current) {
                    throw ExpiredControlSample(wroteInCycle: wroteInCycle)
                }
            }
            try checkBeforeWrite()
            let sensor = snapshot.sensors.first { $0.id == policy.sensorID }
            let uptime = uptimeClock()
            var ramp = ramps[fan.id] ?? RampState()
            if samplingFallback { ramp.resetTemperatureTrend() }
            guard let target = ramp.requestedTarget(for: policy, fan: fan, sensor: sensor, uptime: uptime) else { throw ControlError.invalidRPM }
            let commanded = ramp.update(target: target, sampleTime: sensor?.sampledAt ?? now, uptime: uptime,
                                        fanRange: policy.mode == .sensor ? fan.validRange : nil)
            ramps[fan.id] = ramp
            // 所有权已在本轮读取中核对；目标未变化时无需再次写入和等待 SMC 锁存。
            if confirmedTargets[fan.id] == commanded { continue }
            do { try driver.setTarget(fanID: fan.id, rpm: commanded, beforeWrite: checkBeforeWrite) }
            catch ControlError.samplingInterrupted { throw ExpiredControlSample(wroteInCycle: wroteInCycle) }
            confirmedTargets[fan.id] = commanded
            if let index = lastSnapshot?.fans.firstIndex(where: { $0.id == fan.id }) {
                lastSnapshot?.fans[index].mode = .fixed
                lastSnapshot?.fans[index].target = commanded
                lastSnapshot?.fans[index].controlSampledAt = clock()
            }
            guard ownerConnected() else { throw SessionError.notOwner }
            wroteInCycle = true
            try validateControlSample([policy], in: snapshot, at: max(now, snapshot.timestamp, clock()), wroteInCycle: true)
        }
    }

    /// 仅将有效读数的自然老化归为可恢复延迟。 / Only valid samples that aged naturally are retryable.
    private func validateControlSample(_ requested: [FanPolicy], in snapshot: HardwareSnapshot, at now: Date,
                                       wroteInCycle: Bool) throws {
        do { try PolicyValidator.validate(requested, in: snapshot, at: now) }
        catch ControlError.staleSensor {
            for policy in requested where policy.mode == .sensor {
                guard let sensor = snapshot.sensors.first(where: { $0.id == policy.sensorID }),
                      let sampledAt = sensor.sampledAt, sampledAt <= now,
                      sensor.isFresh(at: sampledAt) else { throw ControlError.staleSensor }
                // 用原采样时刻检查值和配置，不改变实际样本或其时间戳。
                try PolicyValidator.validate([policy], in: snapshot, at: sampledAt)
            }
            throw ExpiredControlSample(wroteInCycle: wroteInCycle)
        }
    }

    private func targetsAtMaximum(in previous: HardwareSnapshot) -> Bool {
        !touched.isEmpty && touched.allSatisfy { id in
            guard let fan = previous.fans.first(where: { $0.id == id }), let maximum = fan.validRange?.upperBound,
                  let target = confirmedTargets[id] else { return false }
            return abs(target - maximum) <= 1
        }
    }

    /// 仅在全部风扇重新读回全速时保留控制。 / Keep control only after every fan is freshly confirmed at maximum.
    private func allFansConfirmedMaximum(in previous: HardwareSnapshot, ownerConnected: () -> Bool) throws -> Bool {
        guard targetsAtMaximum(in: previous) else { return false }
        guard ownerConnected() else { throw SessionError.notOwner }
        let fresh = try driver.controlSnapshot(temperatureSources: [])
        guard ownerConnected() else { throw SessionError.notOwner }
        lastSnapshot = fresh
        try verifyOwnership(in: fresh)
        return touched.allSatisfy { id in
            guard let fan = fresh.fans.first(where: { $0.id == id }), fan.isControlFresh(at: clock()), fan.controlSupported,
                  let maximum = fan.validRange?.upperBound, let target = fan.target else { return false }
            return abs(target - maximum) <= 1
        }
    }

    /// 放弃已确认被接管的风扇，先更新日志再恢复其余风扇。 / Forget confirmed external ownership before restoring the remaining fans.
    private func recoverWithoutTakingOver(_ external: Set<String>) {
        intent = nil
        let remaining = touched.subtracting(external)
        do {
            try journal.save(remaining)
            touched = remaining
            recover(reason: SessionError.externallyControlled.localizedDescription)
        } catch {
            touched = remaining; pending = remaining
            policies = []; temperatureSources = []; ramps = [:]; confirmedTargets = [:]
            samplingFallback = false; recoveryReason = .controlFailure
            journalFailure = true; retriesRemaining = 4
            message = "控制权已被其他程序接管，恢复日志写入失败。"
        }
    }

    private func verifyOwnership(in snapshot: HardwareSnapshot) throws {
        var changed = Set<String>()
        var missing = false
        var stale = false
        for id in touched {
            guard let fan = snapshot.fans.first(where: { $0.id == id }), let mode = fan.mode else {
                missing = true; continue
            }
            if fan.controlSampledAt != nil, !fan.isControlFresh(at: clock()) { stale = true; continue }
            if mode != .fixed { changed.insert(id); continue }
            guard let actual = fan.target, actual.isFinite, let expected = confirmedTargets[id] else {
                missing = true; continue
            }
            if abs(actual - expected) > 1 { changed.insert(id) }
        }
        if !changed.isEmpty { throw ExternalFanTakeover(fans: changed) }
        if missing { throw SessionError.readingsNotReady }
        if stale { throw ControlError.samplingInterrupted }
    }

    private func unavailableControlFeedback() {
        missingFeedbackCycles += 1
        if missingFeedbackCycles >= 3 {
            recover(reason: "连续三次无法确认风扇控制状态，恢复系统自动。")
        } else {
            message = "风扇状态暂时无法确认，等待重新读取。"
        }
    }

    /// 温度延迟时仅在控制权和范围均可确认的情况下保持最高散热。 / Keep maximum cooling only when ownership and ranges are confirmed.
    private func holdMaximumForDelayedSampling(ownerConnected: () -> Bool) throws {
        guard ownerConnected() else { throw SessionError.notOwner }
        let snapshot = try driver.controlSnapshot(temperatureSources: [])
        guard ownerConnected() else { throw SessionError.notOwner }
        try verifyOwnership(in: snapshot)
        lastSnapshot = snapshot
        for id in touched.sorted() {
            guard ownerConnected(), let fan = snapshot.fans.first(where: { $0.id == id }),
                  fan.isControlFresh(at: clock()), fan.controlSupported, let maximum = fan.validRange?.upperBound else {
                throw ControlError.invalidRange
            }
            if confirmedTargets[id] != maximum {
                try driver.setTarget(fanID: id, rpm: maximum) {
                    guard ownerConnected() else { throw SessionError.notOwner }
                    guard fan.isControlFresh(at: clock()) else { throw ControlError.samplingInterrupted }
                }
                guard ownerConnected() else { throw SessionError.notOwner }
                confirmedTargets[id] = maximum
                if let index = lastSnapshot?.fans.firstIndex(where: { $0.id == id }) {
                    lastSnapshot?.fans[index].mode = .fixed
                    lastSnapshot?.fans[index].target = maximum
                    lastSnapshot?.fans[index].controlSampledAt = clock()
                }
            }
            var ramp = RampState()
            _ = ramp.update(target: maximum, sampleTime: clock(), uptime: uptimeClock(), fanRange: fan.validRange)
            ramps[id] = ramp
        }
        samplingFallback = true
        missingFeedbackCycles = 0
        message = "温度采样延迟，风扇暂时全速散热；读数恢复后继续原策略。"
    }

    private func recover(reason: String, cause: RecoveryReason = .controlFailure) {
        if cause != .samplingInterrupted && cause != .postWriteStale && cause != .sleeping { intent = nil }
        nextResume = 0
        lastSnapshot = nil
        policies = []; temperatureSources = []; ramps = [:]; confirmedTargets = [:]; message = reason
        samplingFallback = false
        missingFeedbackCycles = 0
        recoveryReason = cause
        pending.formUnion(touched)
        retriesRemaining = 4
        retryRecovery()
    }

    private func retryRecovery() {
        for id in pending.sorted() {
            do { try driver.restoreAutomatic(fanID: id); pending.remove(id); touched.remove(id) }
            catch { message = "恢复未确认：\(id) · \(error.localizedDescription)" }
        }
        do { try journal.save(pending); journalFailure = false }
        catch {
            journalFailure = true
            message = "恢复日志写入失败：\(error.localizedDescription)"
            // 磁盘状态尚未确认时禁止新控制；下次服务重启会再次读取日志恢复。
            pending.formUnion(touched)
        }
        if pending.isEmpty && !journalFailure { owner = nil; touched = []; retriesRemaining = 0 }
    }
}
