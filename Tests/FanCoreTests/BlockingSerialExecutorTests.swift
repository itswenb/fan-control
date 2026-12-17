import Foundation
import Testing
import FanCore

private actor BlockingProbe {
    private let executor = BlockingSerialExecutor(label: "fancontrol.test.blocked")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    func wait(started: DispatchSemaphore, release: DispatchSemaphore) {
        started.signal()
        _ = release.wait(timeout: .now() + 8)
    }
}

private actor IndependentProbe {
    private let executor = BlockingSerialExecutor(label: "fancontrol.test.independent")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    func respond() -> Bool { true }
}

private final class DelayedFanDriver: FanControlDriver {
    let now = Date()
    var mode = FanMode.automatic
    var target: Double?
    func controlSnapshot(temperatureSources: [ControlTemperatureSource]) throws -> HardwareSnapshot {
        HardwareSnapshot(model: "test", chip: "test", source: .live,
            fans: [FanReading(id: "F0", name: "F0", rpm: 2_000, minimum: 1_000, maximum: 6_000,
                              mode: mode, target: target, sampledAt: now, controlSupported: true)],
            sensors: [], timestamp: now)
    }
    func setTarget(fanID: String, rpm: Double) throws { mode = .fixed; target = rpm }
    func restoreAutomatic(fanID: String) throws { mode = .automatic; target = nil }
}

private final class DelayedFanJournal: ControlJournal {
    private var fans = Set<String>()
    func load() throws -> Set<String> { fans }
    func save(_ fans: Set<String>) throws { self.fans = fans }
}

private actor FanLeaseProbe {
    private let executor = BlockingSerialExecutor(label: "fancontrol.test.fan-lease")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    private let client = UUID()
    private let inbox: LeaseHeartbeatInbox
    private let session: ControlSession

    init(inbox: LeaseHeartbeatInbox) throws {
        self.inbox = inbox
        session = try ControlSession(driver: DelayedFanDriver(), journal: DelayedFanJournal())
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 2_000)], client: client, uptime: 10, now: Date())
    }

    func delayedTick(started: DispatchSemaphore, release: DispatchSemaphore) -> Bool {
        started.signal()
        _ = release.wait(timeout: .now() + 3)
        session.tick(uptime: 18.9, now: Date(), ownerConnected: { inbox.isOpen })
        return session.status.owner == nil && session.status.recoveryReason == .disconnected
    }
}

struct BlockingSerialExecutorTests {
    @Test func slowSamplingConsumesTheIntervalWithoutSchedulingCatchUpBursts() {
        #expect(FanSamplingCadence.control.delay(after: 0.75) == 0.25)
        #expect(FanSamplingCadence.monitoring.delay(after: 1.25) == 0.75)
        #expect(FanSamplingCadence.control.delay(after: 2.456) == 0.2)
        #expect(FanSamplingCadence.monitoring.delay(after: 4) == 0.2)
    }

    @Test func blockedHardwareWorkDoesNotBlockIndependentWorker() async {
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let blocked = BlockingProbe(), independent = IndependentProbe()
        let operation = Task { await blocked.wait(started: started, release: release) }
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: started.wait(timeout: .now() + 2) == .success) }
        }
        guard entered else { release.signal(); await operation.value; Issue.record("The blocked worker did not start"); return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { release.signal() }
        let begin = ProcessInfo.processInfo.systemUptime
        let response = await independent.respond()
        let elapsed = ProcessInfo.processInfo.systemUptime - begin
        release.signal()
        await operation.value
        #expect(response && elapsed < 1, "Independent power work must respond before the blocked fan operation is released")
    }

    @Test func connectionClosingDuringBlockedFanWorkTriggersRecoveryWhenItResumes() async throws {
        let inbox = LeaseHeartbeatInbox(), started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let worker = try FanLeaseProbe(inbox: inbox)
        let operation = Task { await worker.delayedTick(started: started, release: release) }
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: started.wait(timeout: .now() + 2) == .success) }
        }
        guard entered else { release.signal(); _ = await operation.value; Issue.record("The fan worker did not start"); return }
        inbox.close()
        release.signal()
        #expect(await operation.value)
    }

    @Test func fanStatusCacheExpiresWhileHardwareIsBlocked() async {
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let blocked = BlockingProbe(), cache = FanStatusCache(), client = UUID()
        let reply = HelperReply(available: true, status: SessionStatus(owner: client, policies: [], pendingRecovery: [], message: nil))
        cache.publish(reply, at: 10)
        let operation = Task { await blocked.wait(started: started, release: release) }
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: started.wait(timeout: .now() + 2) == .success) }
        }
        guard entered else { release.signal(); await operation.value; Issue.record("The blocked worker did not start"); return }
        #expect(cache.reply(for: client, at: 12).ownsSession)
        #expect(cache.reply(for: client, at: 12).available)
        #expect(cache.reply(for: client, at: 14).stateUnavailable == true)
        #expect(!cache.reply(for: client, at: 14).available)
        release.signal()
        await operation.value
    }
}
