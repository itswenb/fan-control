import Foundation
import FanCore
import FanHardware

private final class TimedFanDriver: FanControlDriver {
    private let device: SMCDevice
    private let power: FanPowerObserver
    init(device: SMCDevice, power: FanPowerObserver) { self.device = device; self.power = power }

    private func timed<T>(_ operation: String, _ body: () throws -> T) rethrows -> T {
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            if elapsed >= 1 { SleepDiagnosticLog.helper.event("fan", "hardware.slow", "operation=\(operation) elapsed=\(elapsed)", error: true) }
        }
        return try body()
    }

    func controlSnapshot(temperatureSources: [ControlTemperatureSource]) throws -> HardwareSnapshot {
        try timed("snapshot") { try device.controlSnapshot(temperatureSources: temperatureSources) }
    }
    func setTarget(fanID: String, rpm: Double) throws {
        try setTarget(fanID: fanID, rpm: rpm, beforeWrite: {})
    }
    func setTarget(fanID: String, rpm: Double, beforeWrite: () throws -> Void) throws {
        try timed("setTarget") {
            try device.setTarget(fanID: fanID, rpm: rpm) {
                guard power.canWrite else { throw ControlError.samplingInterrupted }
                try beforeWrite()
            }
        }
    }
    func restoreAutomatic(fanID: String) throws {
        try timed("restoreAutomatic") { try device.restoreAutomatic(fanID: fanID) }
    }
}

private actor HelperWorker {
    private let executor = BlockingSerialExecutor(label: "com.itswenb.fancontrol.fan-worker")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    private let device = SMCDevice(allowWrites: true)
    private let power: FanPowerObserver
    private var handledSleepEpoch: UInt64 = 0
    let sleepWorker: SleepWorker
    nonisolated let statusCache = FanStatusCache()
    init(sleepWorker: SleepWorker, power: FanPowerObserver) { self.sleepWorker = sleepWorker; self.power = power }
    private var removalOwner: UUID?
    private var session: ControlSession?
    private var initializationError: String?
    private var nextInitializationAttempt: TimeInterval = 0
    private var retryDelay: TimeInterval = 1
    private var ownerConnection: ClientConnection?
    private var ownerSequence: UInt64?

    private func publishStatus(for client: UUID? = nil) -> HelperReply {
        let status = session?.status
        var reply = HelperReply(available: device.controlAvailable && session?.preparingRemoval == false && status?.recoveryBlocked == false,
                                status: status, error: initializationError)
        if !device.controlAvailable, reply.status?.message == nil {
            reply.status?.message = "未检测到可用的风扇调速接口或有效转速范围，目前仅支持监控。"
        }
        reply.fanStatusManaged = true
        reply.fanSleepManaged = power.isRegistered
        if !power.canWrite { reply.available = false }
        reply.controlSnapshot = session?.lastSnapshot
        let uptime = ProcessInfo.processInfo.systemUptime
        statusCache.publish(reply, at: uptime)
        if let connection = ownerConnection, status?.owner != connection.id, status?.intentOwner != connection.id {
            ownerConnection = nil; ownerSequence = nil
        }
        return client.map { statusCache.reply(for: $0, at: uptime) } ?? reply
    }

    private func initialize(force: Bool = false) {
        let uptime = ProcessInfo.processInfo.systemUptime
        guard session == nil, force || uptime >= nextInitializationAttempt else { return }
        do {
            let snapshot = try device.controlSnapshot(temperatureSources: [])
            session = try ControlSession(driver: TimedFanDriver(device: device, power: power), journal: RecoveryJournal(model: snapshot.model))
            if initializationError != nil { SleepDiagnosticLog.helper.event("fan", "initialize.recovered") }
            initializationError = nil
            retryDelay = 1
        } catch {
            if initializationError != error.localizedDescription {
                SleepDiagnosticLog.helper.event("fan", "initialize.failed", SleepDiagnosticLog.describe(error), error: true)
            }
            initializationError = error.localizedDescription
            device.reset()
            nextInitializationAttempt = uptime + retryDelay
            retryDelay = min(30, retryDelay * 2)
        }
    }

    func request(_ request: HelperRequest, connection: ClientConnection, receivedAt: TimeInterval) async -> Data {
        let client = connection.id
        var requestError: (any Error)?
        var applyRequest: HelperRequest?
        var fanCommand: HelperRequest?
        let queueDelay = ProcessInfo.processInfo.systemUptime - receivedAt
        do {
            guard connection.isOpen else { throw SessionError.notOwner }
            if (request.operation == .apply || request.operation == .restore), let sequence = request.fanIntentSequence {
                if let completed = connection.inbox.lastFanCommand, sequence <= completed.sequence {
                    var reply = statusCache.reply(for: client, at: ProcessInfo.processInfo.systemUptime)
                    reply.fanCommand = completed
                    reply.error = sequence == completed.sequence ? completed.error : SessionError.notOwner.localizedDescription
                    return (try? JSONEncoder().encode(reply)) ?? Data()
                }
                fanCommand = request
            }
            // 新策略进入串行队列后才取代旧意图，避免拒绝或等待的新策略中断健康的调速周期。
            if request.operation == .apply, let sequence = request.fanIntentSequence {
                connection.inbox.recordFanIntent(sequence)
            }
            let currentIntent = { connection.isOpen && (request.fanIntentSequence.map { connection.inbox.isCurrentFanIntent($0) } ?? true) }
            if queueDelay >= 1 {
                SleepDiagnosticLog.helper.event("fan", "request.delayed", "operation=\(request.operation.rawValue) queueSeconds=\(queueDelay)", error: true)
            }
            if request.operation.isSleepOperation {
                guard removalOwner == nil || request.operation != .sleepEnable else { throw SleepInhibitionError.busy }
                let reply = await sleepWorker.request(request.operation, client: client, isOpen: { connection.isOpen })
                return (try? JSONEncoder().encode(reply)) ?? Data()
            }
            if request.operation == .prepareUninstall {
                guard removalOwner == nil || removalOwner == client else { throw SleepInhibitionError.busy }
                removalOwner = client
                let reply = await sleepWorker.request(.prepareUninstall, client: client, isOpen: { connection.isOpen })
                if let error = reply.error { removalOwner = nil; throw HelperOperationError(message: error) }
                do {
                    guard connection.isOpen else { throw SessionError.notOwner }
                    try session?.prepareRemoval(client: client)
                } catch {
                    _ = await sleepWorker.request(.cancelUninstall, client: client, isOpen: { connection.isOpen })
                    removalOwner = nil
                    throw error
                }
                _ = publishStatus()
                return (try? JSONEncoder().encode(HelperReply(available: false, status: session?.status))) ?? Data()
            }
            if request.operation == .cancelUninstall {
                guard removalOwner == client else { throw SessionError.notOwner }
                _ = await sleepWorker.request(.cancelUninstall, client: client, isOpen: { connection.isOpen })
                try session?.cancelRemoval(client: client)
                removalOwner = nil
                _ = publishStatus()
                return (try? JSONEncoder().encode(HelperReply(available: false, status: session?.status))) ?? Data()
            }
            synchronizePowerState()
            if !power.state.sleeping { initialize(force: request.operation == .restore) }
            if request.operation != .status {
                guard let session else { throw HelperOperationError(message: initializationError ?? ControlError.readOnly.localizedDescription) }
                switch request.operation {
                case .status: break
                case .restore:
                    guard currentIntent() else { throw SessionError.notOwner }
                    try session.release(client: client)
                case .prepareUninstall, .cancelUninstall, .sleepStatus, .sleepEnable, .sleepHeartbeat, .sleepDisable, .sleepDiagnostics: break
                case .apply:
                    applyRequest = request
                    guard removalOwner == nil, currentIntent(), device.controlAvailable else { throw ControlError.readOnly }
                    guard power.canWrite else { throw SessionError.readingsNotReady }
                    let state = ProcessInfo.processInfo.thermalState
                    guard state != .serious, state != .critical else { throw ControlError.readOnly }
                    try session.apply(request.policies, temperatureSources: request.temperatureSources,
                                      client: client, uptime: ProcessInfo.processInfo.systemUptime, now: Date(),
                                      ownerConnected: currentIntent)
                    // 写入期间连接关闭或收到新意图时立即恢复。 / Restore immediately if the connection closed or the intent changed during the write.
                    guard currentIntent() else { session.disconnected(client: client); throw SessionError.notOwner }
                }
            }
        } catch {
            requestError = error
        }
        var response = publishStatus(for: client)
        if let applyRequest, response.ownsSession || response.ownsIntent == true, connection.isOpen,
           applyRequest.fanIntentSequence.map({ connection.inbox.isCurrentFanIntent($0) }) ?? true {
            ownerConnection = connection; ownerSequence = applyRequest.fanIntentSequence
        }
        if let fanCommand, let sequence = fanCommand.fanIntentSequence {
            let outcome: FanCommandReceipt.Outcome
            if let error = requestError as? SessionError, error.isSamplingDelay,
               response.ownsIntent == true, response.status?.desiredPolicies == fanCommand.policies {
                outcome = .deferred
            } else if requestError != nil {
                outcome = .rejected
            } else {
                outcome = fanCommand.operation == .restore ? .released : .applied
            }
            let receipt = FanCommandReceipt(sequence: sequence, outcome: outcome, error: requestError?.localizedDescription)
            connection.inbox.completeFanCommand(receipt)
            response.fanCommand = receipt
        }
        if let error = requestError {
            response.error = error.localizedDescription
            if let error = error as? SessionError, case .readingsNotReady = error {
                response.readingsNotReady = true
            }
            if let error = error as? SessionError, case .confirmedWriteStale = error {
                response.confirmedWriteStale = true
            }
            if let error = error as? SessionError, case .controlSampleExpired = error {
                response.controlSampleExpired = true
                SleepDiagnosticLog.helper.event("fan", "apply.sample_expired", "stage=beforeTargetWrite recoveryBlocked=\(session?.status.recoveryBlocked == true)")
            }
        }
        return (try? JSONEncoder().encode(response)) ?? Data()
    }

    func tick() {
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            if elapsed >= 1 { SleepDiagnosticLog.helper.event("fan", "tick.slow", "elapsed=\(elapsed)", error: true) }
        }
        synchronizePowerState()
        guard !power.state.sleeping else { _ = publishStatus(); return }
        initialize()
        let state = ProcessInfo.processInfo.thermalState
        let connection = ownerConnection, sequence = ownerSequence
        let previous = session?.status
        session?.tick(uptime: ProcessInfo.processInfo.systemUptime, now: Date(), thermalEmergency: state == .serious || state == .critical,
                      ownerConnected: { connection?.isOpen == true && (sequence.map { connection?.inbox.isCurrentFanIntent($0) == true } ?? true) })
        if let status = session?.status, status.message != previous?.message || status.owner != previous?.owner {
            SleepDiagnosticLog.helper.event("fan", "state.changed", "owner=\(status.owner?.uuidString ?? "none") intent=\(status.intentOwner?.uuidString ?? "none") reason=\(status.recoveryReason?.rawValue ?? "none") blocked=\(status.recoveryBlocked) message=\(status.message ?? "none")")
        }
        _ = publishStatus()
    }

    func powerChanged() {
        synchronizePowerState()
        _ = publishStatus()
    }

    private func synchronizePowerState() {
        let state = power.state
        if handledSleepEpoch != state.epoch {
            let hadIntent = session?.status.intentOwner != nil
            session?.prepareForSleep()
            handledSleepEpoch = state.epoch
            if hadIntent {
                let blocked = session?.status.recoveryBlocked == true
                SleepDiagnosticLog.helper.event("fan", "power.sleep", "epoch=\(state.epoch) recoveryBlocked=\(blocked)", error: blocked)
            }
        }
        if !state.sleeping, session?.suspendedForSleep == true {
            let hasIntent = session?.status.intentOwner != nil
            if hasIntent || session?.status.recoveryBlocked == true {
                // 唤醒后重新打开 SMC，避免使用睡眠前的连接和能力缓存。
                device.reset()
            }
            session?.wakeFromSleep()
            if hasIntent {
                SleepDiagnosticLog.helper.event("fan", "power.wake", "epoch=\(state.epoch) awaitingFreshControlSample=true")
            }
        }
        power.acknowledgeTransition(epoch: state.epoch)
    }
    func disconnected(_ id: UUID) {
        session?.disconnected(client: id)
        if ownerConnection?.id == id { ownerConnection = nil; ownerSequence = nil }
        if removalOwner == id { removalOwner = nil }
        _ = publishStatus()
    }

}

private struct HelperOperationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// XPC 关闭回调先同步失效此标记，避免排队中的旧请求在断连后重新取得控制。
private final class ClientConnection: @unchecked Sendable {
    let id = UUID()
    let inbox = LeaseHeartbeatInbox()
    var isOpen: Bool { inbox.isOpen }
    func close() { inbox.close() }
}

private final class Endpoint: NSObject, FanHelperProtocol, Sendable {
    let connection: ClientConnection
    let worker: HelperWorker
    init(connection: ClientConnection, worker: HelperWorker) { self.connection = connection; self.worker = worker }
    func request(_ data: Data, reply: @escaping @Sendable (Data) -> Void) {
        let receivedAt = ProcessInfo.processInfo.systemUptime
        guard data.count <= 65_536, let request = try? JSONDecoder().decode(HelperRequest.self, from: data),
              request.version == HelperConstants.protocolVersion, request.policies.count <= 16 else {
            let invalid = HelperReply(available: false, error: ControlError.invalidConfiguration.localizedDescription)
            reply((try? JSONEncoder().encode(invalid)) ?? Data())
            return
        }
        // 恢复自动需要立即撤销仍在执行中的写入，不能等到当前硬件调用返回后才登记。
        if request.operation == .restore, let sequence = request.fanIntentSequence {
            connection.inbox.recordFanIntent(sequence)
        }
        if request.operation == .sleepHeartbeat { connection.inbox.recordSleepHeartbeat(at: receivedAt) }
        if request.operation == .status {
            let completed = connection.inbox.lastFanCommand
            var status = worker.statusCache.reply(for: connection.id, at: receivedAt)
            status.fanCommand = completed
            reply((try? JSONEncoder().encode(status)) ?? Data())
            return
        }
        if request.operation == .sleepHeartbeat,
           let cached = connection.inbox.recentSleepReply(at: receivedAt),
           let data = try? JSONEncoder().encode(cached) {
            reply(data)
            return
        }
        if request.operation == .sleepHeartbeat {
            // 防休眠心跳没有近期状态时不能确认硬件状态。 / A sleep heartbeat without a fresh snapshot confirms no hardware state.
            var unavailable = HelperReply(available: false)
            unavailable.stateUnavailable = true
            reply((try? JSONEncoder().encode(unavailable)) ?? Data())
            return
        }
        Task {
            // 电源请求也绕过风扇执行器，SMC 阻塞不能饿死电源租约。 / Route power requests independently of SMC stalls.
            if request.operation.isSleepOperation {
                let response = await worker.sleepWorker.request(request.operation, client: connection.id,
                    isOpen: { self.connection.isOpen }, receivedAt: receivedAt,
                    latestHeartbeat: { self.connection.inbox.latestSleepHeartbeat }, inbox: self.connection.inbox)
                reply((try? JSONEncoder().encode(response)) ?? Data())
            } else {
                reply(await worker.request(request, connection: connection, receivedAt: receivedAt))
            }
        }
    }
}

private final class Listener: NSObject, NSXPCListenerDelegate {
    let worker: HelperWorker
    let requirement: String
    init(worker: HelperWorker, requirement: String) { self.worker = worker; self.requirement = requirement }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let client = ClientConnection(), worker = self.worker
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: FanHelperProtocol.self)
        connection.exportedObject = Endpoint(connection: client, worker: worker)
        connection.invalidationHandler = {
            client.close()
            Task { await worker.disconnected(client.id) }
            Task { await worker.sleepWorker.disconnected(client.id) }
        }
        connection.interruptionHandler = {
            client.close()
            Task { await worker.disconnected(client.id) }
            Task { await worker.sleepWorker.disconnected(client.id) }
        }
        connection.resume()
        return true
    }
}

if BacklightSession.runIfRequested() { exit(0) }
if LocalInstallation.runIfRequested() { exit(0) }
guard geteuid() == 0, let trust = try? InstalledTrust.read(),
      (try? trust.helper.validateRunningProcess()) != nil else {
    FileHandle.standardError.write(Data("Helper requires root and the installed code identity.\n".utf8))
    exit(1)
}
SleepDiagnosticLog.helper.event("helper", "process.start", "protocol=\(HelperConstants.protocolVersion) hash=\(trust.helper.hash) OS=\(ProcessInfo.processInfo.operatingSystemVersionString)")
let requirement = trust.client.requirement
private let sleepWorker = SleepWorker()
private let fanPower = FanPowerObserver()
private let worker = HelperWorker(sleepWorker: sleepWorker, power: fanPower)
fanPower.start { await worker.powerChanged() }
if !fanPower.isRegistered {
    SleepDiagnosticLog.helper.event("fan", "power.registration_failed", "usingAppSleepNotifications=true", error: true)
}
private let delegate = Listener(worker: worker, requirement: requirement)
let listener = NSXPCListener(machServiceName: HelperConstants.machService)
listener.delegate = delegate
listener.resume()
Task(priority: .userInitiated) {
    while !Task.isCancelled {
        let started = ProcessInfo.processInfo.systemUptime
        await worker.tick()
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        try? await Task.sleep(for: .seconds(FanSamplingCadence.control.delay(after: elapsed)))
    }
}
Task(priority: .userInitiated) {
    while !Task.isCancelled {
        await sleepWorker.tick()
        try? await Task.sleep(for: .seconds(1))
    }
}
RunLoop.current.run()
