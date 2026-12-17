import Foundation
import Testing
import FanCore
@testable import FanHardware

private final class MemorySMC: SMCTransport {
    var values: [String: (type: String, bytes: [UInt8])] = [:]
    var reads: [String] = []
    var writes: [String] = []
    var ignoreWrites = false
    var transientValues: [String: (type: String, bytes: [UInt8])] = [:]
    var unavailableOnNextRead = Set<String>()
    var cachedUnavailable = Set<String>()
    var reopens = 0
    var onReopen: (() -> Void)?
    var onRead: ((String) -> Void)?
    var modeWriteDelayReads = 0
    private var pendingModes: [String: (readsRemaining: Int, bytes: [UInt8])] = [:]

    init() {
        values["FNum"] = ("ui8 ", [2])
        for id in ["F0", "F1"] {
            values[id + "md"] = ("ui8 ", [0])
            set(id + "Ac", 2_000); set(id + "Mn", 1_200)
            set(id + "Mx", 6_000); set(id + "Tg", 0)
        }
        set("Tp01", 60); set("Tp09", 50); set("Tg05", 55)
    }

    func set(_ key: String, _ value: Double) {
        let bits = Float(value).bitPattern
        values[key] = ("flt ", (0..<4).map { UInt8(truncatingIfNeeded: bits >> ($0 * 8)) })
    }
    func read(_ key: String) throws -> (type: String, bytes: [UInt8]) {
        reads.append(key)
        onRead?(key)
        if unavailableOnNextRead.remove(key) != nil { cachedUnavailable.insert(key) }
        guard !cachedUnavailable.contains(key) else { throw HardwareError.invalidResponse }
        if let transient = transientValues.removeValue(forKey: key) { return transient }
        if var pending = pendingModes[key] {
            if pending.readsRemaining == 0 {
                values[key] = ("ui8 ", pending.bytes)
                pendingModes.removeValue(forKey: key)
            } else {
                pending.readsRemaining -= 1
                pendingModes[key] = pending
            }
        }
        guard let value = values[key] else { throw HardwareError.invalidResponse }
        return value
    }
    func write(_ key: String, bytes: [UInt8]) throws {
        writes.append(key)
        guard let value = values[key] else { throw HardwareError.invalidResponse }
        guard !ignoreWrites else { return }
        if key.hasSuffix("Tg"), pendingModes.keys.contains(where: { $0.prefix(2) == key.prefix(2) }) {
            throw HardwareError.invalidResponse
        }
        if modeWriteDelayReads > 0, key.hasSuffix("md") || key.hasSuffix("Md") {
            pendingModes[key] = (modeWriteDelayReads, bytes)
        } else {
            values[key] = (value.type, bytes)
        }
    }
    func reopen() throws {
        reopens += 1
        cachedUnavailable.removeAll()
        onReopen?()
    }
}

private final class SamplingJournal: ControlJournal {
    var fans = Set<String>()
    func load() throws -> Set<String> { fans }
    func save(_ fans: Set<String>) throws { self.fans = fans }
}

struct ControlSamplingTests {
    @Test func confirmedWritesReuseCapabilitiesAndTelemetryDoesNotReadControlKeys() throws {
        let smc = MemorySMC()
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        _ = try device.controlSnapshot(temperatureSources: [])
        smc.reads = []
        try device.setTarget(fanID: "F0", rpm: 3_000)
        #expect(!smc.reads.contains("F0Mn") && !smc.reads.contains("F0Mx") && !smc.reads.contains("F0Ac"))
        #expect(smc.number("F0Tg") == 3_000 && smc.values["F0md"]?.bytes == [1])
        smc.reads = []
        let snapshot = try device.telemetrySnapshot(temperatureSources: [])
        #expect(smc.reads == ["F0Ac", "F1Ac"])
        #expect(snapshot.fans.allSatisfy { $0.rpm == 2_000 && $0.isFresh(at: Date()) && $0.mode == nil })
    }

    @Test(arguments: [true, false])
    func targetWriteWaitsForModeToTakeEffect(manual: Bool) throws {
        let smc = MemorySMC()
        smc.modeWriteDelayReads = 2
        if !manual {
            smc.values["F0md"] = ("ui8 ", [1])
            smc.set("F0Tg", 2_800)
        }
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        if manual { try device.setTarget(fanID: "F0", rpm: 3_000) }
        else { try device.restoreAutomatic(fanID: "F0") }
        #expect(smc.writes == ["F0md", "F0Tg"])
        #expect(smc.values["F0md"]?.bytes == [manual ? 1 : 0])
        #expect(smc.number("F0Tg") == (manual ? 3_000 : 0))
    }

    @Test(arguments: [true, false])
    func cancellationDuringSMCReadPreventsFurtherWrites(afterModeWrite: Bool) throws {
        let smc = MemorySMC()
        smc.modeWriteDelayReads = 2
        var cancelled = false
        smc.onRead = { [weak smc] key in
            if key == "F0md", !afterModeWrite || smc?.writes.contains("F0md") == true { cancelled = true }
        }
        let device: any FanControlDriver = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })

        #expect(throws: SessionError.notOwner) {
            try device.setTarget(fanID: "F0", rpm: 3_000, beforeWrite: {
                if cancelled { throw SessionError.notOwner }
            })
        }

        #expect(smc.writes == (afterModeWrite ? ["F0md"] : []) && smc.number("F0Tg") == 0)
    }

    @Test func controlReadsReuseFanCapabilitiesButRecheckModeAndTarget() throws {
        let smc = MemorySMC()
        var clock: TimeInterval = 0
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] }, uptime: { clock })
        _ = try device.controlSnapshot(temperatureSources: [])
        smc.reads = []
        smc.values["F0md"] = ("ui8 ", [1])
        smc.set("F0Tg", 4_500)
        let current = try device.controlSnapshot(temperatureSources: [])
        #expect(!smc.reads.contains("FNum") && !smc.reads.contains("F0Mn") && !smc.reads.contains("F0Mx"))
        #expect(current.fans[0].mode == .fixed && current.fans[0].target == 4_500)
        clock = 301
        smc.reads = []
        _ = try device.controlSnapshot(temperatureSources: [])
        #expect(smc.reads.contains("FNum") && smc.reads.contains("F0Mx"))
    }

    @Test func monitoringReusesLibraryCatalogAndReadsFreshValuesWithoutScanning() throws {
        let smc = MemorySMC()
        var catalogCalls = 0
        let device = SMCDevice(allowWrites: false, connection: smc, monitoringTemperatures: { date in
            catalogCalls += 1
            return [SensorReading(id: "Tp01", name: "Library P-Core 1", group: .cpu, celsius: 60, sampledAt: date)]
        })
        #expect(try device.snapshot().sensors[0].name == "Library P-Core 1")
        smc.set("Tp01", 70)
        smc.reads = []
        let next = try device.snapshot()
        #expect(catalogCalls == 1)
        #expect(next.sensors[0].name == "Library P-Core 1" && next.sensors[0].celsius == 70)
        #expect(smc.reads.filter { $0.hasPrefix("T") } == ["Tp01"])
        #expect(smc.writes.isEmpty)
        device.refreshTemperatureCatalog()
        _ = try device.snapshot()
        #expect(catalogCalls == 2)
    }

    @Test func invalidCachedSensorFallsBackToLibraryWithoutPublishingBadTemperature() throws {
        let smc = MemorySMC()
        var catalogCalls = 0
        let device = SMCDevice(allowWrites: false, connection: smc, monitoringTemperatures: { date in
            catalogCalls += 1
            return [SensorReading(id: "Tp01", name: "Library P-Core 1", group: .cpu, celsius: 60, sampledAt: date)]
        })
        _ = try device.snapshot()
        smc.set("Tp01", 6)
        let next = try device.snapshot()
        #expect(catalogCalls == 2 && next.sensors[0].celsius == 60)
        #expect(smc.writes.isEmpty)
    }

    @Test func fixedControlDoesNotInvokeMonitoringOrHIDAndDoesNotRepeatWrites() throws {
        let smc = MemorySMC()
        var monitoringCalls = 0, hidCalls = 0
        let device = SMCDevice(allowWrites: true, connection: smc,
                               monitoringTemperatures: { _ in monitoringCalls += 1; return [] },
                               hidTemperatures: { hidCalls += 1; return [] })
        let session = try ControlSession(driver: device, journal: SamplingJournal()), client = UUID()
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 6_000)], client: client, uptime: 10, now: Date())
        let initialWrites = smc.writes
        for uptime in 11...30 {
            session.tick(uptime: Double(uptime), now: Date())
        }
        #expect(session.status.owner == client)
        #expect(smc.writes == initialWrites)
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 5_975)], client: client, uptime: 31, now: Date())
        #expect(smc.number("F0Tg") == 5_975 && smc.writes == initialWrites + ["F0Tg"])
        try session.release(client: client)
        #expect(session.status.owner == nil)
        #expect(monitoringCalls == 0 && hidCalls == 0)
        #expect(!smc.reads.contains(where: { $0.hasPrefix("T") || $0 == "#KEY" }))
        #expect(smc.values["F0md"]?.bytes == [0])
    }

    @Test func writesAndRecoveryOnlyReadTheAffectedFanEvenWhenMonitoringIsUnavailable() throws {
        let smc = MemorySMC()
        var monitoringCalls = 0
        let device = SMCDevice(allowWrites: true, connection: smc,
                               monitoringTemperatures: { _ in monitoringCalls += 1; return [] })
        try device.setTarget(fanID: "F0", rpm: 3_000)
        #expect(smc.reads.allSatisfy { $0.hasPrefix("F0") })
        // 恢复不依赖温度、风扇数量、当前转速或转速范围。
        for key in ["FNum", "F0Ac", "F0Mn", "F0Mx"] { smc.values.removeValue(forKey: key) }
        smc.reads = []
        try device.restoreAutomatic(fanID: "F0")
        #expect(smc.reads.allSatisfy { ["F0Tg", "F0md"].contains($0) })
        #expect(monitoringCalls == 0)
        #expect(smc.values["F0md"]?.bytes == [0])
    }

    @Test(arguments: ["F0md", "F0Md"])
    func missingTargetDoesNotPreventModeOnlyRecovery(modeKey: String) throws {
        let smc = MemorySMC(), journal = SamplingJournal(), client = UUID()
        if modeKey == "F0Md" { smc.values[modeKey] = smc.values.removeValue(forKey: "F0md") }
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        let session = try ControlSession(driver: device, journal: journal)
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: Date())
        smc.values.removeValue(forKey: "F0Tg")
        smc.modeWriteDelayReads = 2
        smc.writes = []

        try session.release(client: client)

        #expect(smc.writes == [modeKey] && smc.values[modeKey]?.bytes == [0])
        #expect(session.status.owner == nil && !session.status.recoveryBlocked && journal.fans.isEmpty)
    }

    @Test func missingModeKeepsRecoveryPendingWithoutWritingTarget() throws {
        let smc = MemorySMC(), journal = SamplingJournal(), client = UUID()
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        let session = try ControlSession(driver: device, journal: journal)
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: Date())
        smc.values.removeValue(forKey: "F0md")
        smc.writes = []

        #expect(throws: SessionError.recoveryRequired) { try session.release(client: client) }

        #expect(smc.writes.isEmpty && smc.number("F0Tg") == 3_000)
        #expect(session.status.recoveryBlocked && journal.fans == ["F0"])
    }

    @Test func selectedAverageSharesReadsAndSkipsUnrelatedTemperatures() throws {
        let smc = MemorySMC()
        var hidCalls = 0
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] },
                               hidTemperatures: { hidCalls += 1; return [] })
        let sources = [ControlTemperatureSource(id: SensorCatalog.cpuAverageKey, group: .cpu, keys: ["Tp01", "Tp09"]),
                       ControlTemperatureSource(id: "Tp01", group: .cpu, keys: ["Tp01"])]
        let snapshot = try device.controlSnapshot(temperatureSources: sources)
        #expect(snapshot.sensors.map(\.celsius) == [55, 60])
        #expect(smc.reads.filter { $0 == "Tp01" }.count == 1)
        #expect(smc.reads.filter { $0 == "Tp09" }.count == 1)
        #expect(!smc.reads.contains("Tg05"))
        #expect(smc.reopens == 0)
        #expect(hidCalls == 0)
    }

    @Test func transientSMCReadIsRetriedOnceWithoutDroppingAverageMembersOrRewritingTargets() throws {
        let smc = MemorySMC(), journal = SamplingJournal(), client = UUID()
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        let session = try ControlSession(driver: device, journal: journal)
        let source = ControlTemperatureSource(id: SensorCatalog.cpuAverageKey, group: .cpu, keys: ["Tp01", "Tp09"])
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: source.id, low: 40, high: 80)
        try session.apply([policy], temperatureSources: [source], client: client, uptime: 10, now: Date())
        let writes = smc.writes
        smc.reads = []
        smc.transientValues["Tp09"] = ("flt ", [0, 0, 0, 0])
        session.tick(uptime: 11, now: Date())
        #expect(session.status.owner == client)
        #expect(smc.writes == writes)
        #expect(smc.reads.filter { $0 == "Tp01" }.count == 2)
        #expect(smc.reads.filter { $0 == "Tp09" }.count == 2)
        #expect(!smc.reads.contains("Tg05"))
        #expect(smc.reopens == 1)
    }

    @Test func sensorTargetsIgnoreJitterButFollowSustainedChangesAndReachMaximumImmediately() throws {
        let smc = MemorySMC(), client = UUID()
        var uptime: TimeInterval = 10
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        let session = try ControlSession(driver: device, journal: SamplingJournal(), uptimeClock: { uptime })
        let source = ControlTemperatureSource(id: "Tp01", group: .cpu, keys: ["Tp01"])
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: source.id, low: 40, high: 80)
        try session.apply([policy], temperatureSources: [source], client: client, uptime: uptime, now: Date())
        #expect(smc.number("F0Tg")?.rounded() == 2_897)
        smc.writes = []

        let steps: [(temperature: Double, target: Double)] = [
            (60.25, 2_897), (59.8, 2_897), (60.2, 2_897), (59.9, 2_897),
            (65, 3_572), (55, 3_572), (55, 3_572), (64.9, 3_572),
            (55, 3_572), (55, 3_572), (55, 3_372), (55, 3_172),
            (79.75, 5_955), (80, 6_000)
        ]
        for (index, (temperature, target)) in steps.enumerated() {
            smc.set("Tp01", temperature)
            uptime += 1
            session.tick(uptime: uptime, now: Date())
            #expect(smc.number("F0Tg")?.rounded() == target, "\(temperature) °C at sample \(index + 1)")
        }
        #expect(session.status.owner == client)
        #expect(smc.writes == Array(repeating: "F0Tg", count: 5))
    }

    @Test func slowSamplingHoldsMaximumUntilFreshReadingsReturn() throws {
        let smc = MemorySMC(), journal = SamplingJournal(), client = UUID()
        var clock: TimeInterval = 0
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] }, uptime: { clock })
        let session = try ControlSession(driver: device, journal: journal)
        let source = ControlTemperatureSource(id: SensorCatalog.cpuAverageKey, group: .cpu, keys: ["Tp01", "Tp09"])
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: source.id, low: 40, high: 80)
        try session.apply([policy], temperatureSources: [source], client: client, uptime: 10, now: Date())
        smc.reads = []; smc.writes = []
        smc.set("Tp09", 0)
        smc.onRead = { key in if key == "Tp09" { clock = 4 } }
        session.tick(uptime: 11, now: Date())
        #expect(session.status.owner == client && session.status.message?.contains("暂时全速") == true)
        #expect(smc.reopens == 0 && smc.reads.filter { $0 == "Tp09" }.count == 1)
        #expect(smc.values["F0md"]?.bytes == [1] && journal.fans == ["F0"])
        #expect(smc.number("F0Tg") == 6_000)
        smc.onRead = nil
        smc.set("Tp09", 50)
        session.tick(uptime: 12, now: Date())
        #expect(session.status.owner == client && session.status.message == nil)
        #expect(smc.number("F0Tg") == 6_000)
        session.tick(uptime: 13, now: Date())
        #expect(smc.number("F0Tg") == 6_000)
        session.tick(uptime: 14, now: Date())
        #expect((smc.number("F0Tg") ?? 6_000) < 6_000)
    }

    @Test func slowStaticDiscoveryDoesNotConsumeFreshTemperatureBudget() throws {
        let smc = MemorySMC()
        var clock: TimeInterval = 0
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] }, uptime: { clock })
        smc.onRead = { key in if key == "FNum" { clock = 4 } }
        let source = ControlTemperatureSource(id: "Tp01", group: .cpu, keys: ["Tp01"])
        let snapshot = try device.controlSnapshot(temperatureSources: [source])
        #expect(snapshot.sensors[0].celsius == 60)
        #expect(smc.reads.contains("Tp01") && smc.reopens == 0 && smc.writes.isEmpty)
    }

    @Test func slowFallbackRestoresAutomaticAndMayResumeAfterConfirmation() throws {
        let smc = MemorySMC(), journal = SamplingJournal(), client = UUID()
        var clock: TimeInterval = 0
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] }, uptime: { clock })
        let session = try ControlSession(driver: device, journal: journal)
        let source = ControlTemperatureSource(id: "Tp01", group: .cpu, keys: ["Tp01"])
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: source.id, low: 40, high: 80)
        try session.apply([policy], temperatureSources: [source], client: client, uptime: 10, now: Date())
        smc.writes = []
        smc.onRead = { key in
            if key == "Tp01" { clock = 4 }
            else if key == "F0md" && clock >= 4 { clock += 4 }
        }
        session.tick(uptime: 11, now: Date())
        #expect(session.status.owner == nil && session.status.recoveryReason == .samplingInterrupted)
        #expect(session.status.recoveryReason?.permitsAutomaticResume == true)
        #expect(!session.status.recoveryBlocked && journal.fans.isEmpty)
        #expect(smc.values["F0md"]?.bytes == [0] && smc.writes == ["F0md", "F0Tg"])
    }

    @Test func disconnectDuringSlowSamplingNeverStartsMaximumFallback() throws {
        let smc = MemorySMC(), journal = SamplingJournal(), client = UUID()
        var clock: TimeInterval = 0, connected = true
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] }, uptime: { clock })
        let session = try ControlSession(driver: device, journal: journal)
        let source = ControlTemperatureSource(id: "Tp01", group: .cpu, keys: ["Tp01"])
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: source.id, low: 40, high: 80)
        try session.apply([policy], temperatureSources: [source], client: client, uptime: 10, now: Date())
        smc.writes = []
        smc.onRead = { key in if key == "Tp01" { clock = 4; connected = false } }
        session.tick(uptime: 11, now: Date(), ownerConnected: { connected })
        #expect(session.status.owner == nil && session.status.recoveryReason == .disconnected)
        #expect(smc.values["F0md"]?.bytes == [0] && smc.writes == ["F0md", "F0Tg"] && journal.fans.isEmpty)
    }

    @Test func controlSnapshotNeverWaitsForRPMTelemetry() throws {
        let smc = MemorySMC()
        var clock: TimeInterval = 0
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] }, uptime: { clock })
        smc.onRead = { key in if key == "F0Ac" { clock = 4 } }
        let snapshot = try device.controlSnapshot(temperatureSources: [])
        #expect(!smc.reads.contains("F0Ac") && !smc.reads.contains("F1Ac"))
        #expect(snapshot.fans.allSatisfy { $0.rpm == nil && $0.isControlFresh(at: Date()) })
        #expect(smc.writes.isEmpty)
    }

    @Test func slowPreflightNeverWritesAndCanRetryWhenSamplingRecovers() throws {
        let smc = MemorySMC(), journal = SamplingJournal(), client = UUID()
        var clock: TimeInterval = 0
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] }, uptime: { clock })
        let session = try ControlSession(driver: device, journal: journal)
        let policy = FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)
        smc.onRead = { key in if key == "F0md" { clock = 4 } }
        do {
            try session.apply([policy], client: client, uptime: 10, now: Date())
            Issue.record("Slow preflight must fail")
        } catch SessionError.readingsNotReady {
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(smc.writes.isEmpty && journal.fans.isEmpty && session.status.owner == nil)
        smc.onRead = nil
        try session.apply([policy], client: client, uptime: 11, now: Date())
        #expect(session.status.owner == client)
    }

    @Test func blockedHardwareReadCannotApplyAStaleTargetAfterItReturns() async throws {
        let result: (Bool, Bool, [String]) = try await withCheckedThrowingContinuation { continuation in
            // 在独立线程模拟阻塞，避免饿死其他并发测试。 / Simulate blocking on a separate thread without starving concurrent tests.
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let smc = MemorySMC(), journal = SamplingJournal(), client = UUID()
                    let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
                    let session = try ControlSession(driver: device, journal: journal)
                    let source = ControlTemperatureSource(id: "Tp01", group: .cpu, keys: ["Tp01"])
                    let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: source.id, low: 40, high: 80)
                    try session.apply([policy], temperatureSources: [source], client: client, uptime: 10, now: Date())
                    smc.writes = []
                    smc.set("Tp01", 80)
                    smc.onRead = { key in if key == "Tp01" { Thread.sleep(forTimeInterval: 3.1) } }
                    session.tick(uptime: 11, now: Date())
                    continuation.resume(returning: (session.status.owner == client && session.status.message?.contains("暂时全速") == true,
                                                    smc.number("F0Tg") == 6_000 && journal.fans == ["F0"], smc.writes))
                } catch { continuation.resume(throwing: error) }
            }
        }
        #expect(result.0)
        #expect(result.1)
        #expect(result.2 == ["F0Tg"])
    }

    @Test(arguments: ["F0md", "F1Tg"])
    func transientFeedbackLossReopensOnceAndRevalidatesBothFans(key: String) throws {
        let smc = MemorySMC(), client = UUID()
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        let session = try ControlSession(driver: device, journal: SamplingJournal())
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .sensor, sensorID: "Tp01", low: 55, high: 85) }
        let source = ControlTemperatureSource(id: "Tp01", group: .cpu, keys: ["Tp01"])
        try session.apply(policies, temperatureSources: [source], client: client, uptime: 10, now: Date())
        smc.writes = []
        smc.set("Tp01", 88)
        smc.unavailableOnNextRead.insert(key)
        session.tick(uptime: 11, now: Date())
        #expect(smc.reopens == 1 && session.status.owner == client)
        #expect(smc.writes == ["F0Tg", "F1Tg"])
        #expect(smc.number("F0Tg") == 6_000 && smc.number("F1Tg") == 6_000)
    }

    @Test func feedbackStillUnavailableAfterReopenCanRecoverOnNextTick() throws {
        let smc = MemorySMC(), client = UUID()
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        let session = try ControlSession(driver: device, journal: SamplingJournal())
        let rule = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "Tp01", low: 55, high: 85)
        let source = ControlTemperatureSource(id: "Tp01", group: .cpu, keys: ["Tp01"])
        try session.apply([rule], temperatureSources: [source], client: client, uptime: 10, now: Date())
        smc.writes = []
        smc.set("Tp01", 90)
        smc.unavailableOnNextRead.insert("F0md")
        smc.onReopen = { [unowned smc] in smc.unavailableOnNextRead.insert("F0md") }
        session.tick(uptime: 11, now: Date())
        #expect(smc.reopens == 1 && smc.writes.isEmpty)
        smc.onReopen = nil
        session.tick(uptime: 12, now: Date())
        #expect(smc.reopens == 2 && session.status.owner == client && session.status.message == nil)
        #expect(smc.writes == ["F0Tg"] && smc.number("F0Tg") == 6_000)
    }

    @Test func interruptedTemperatureTransportReleasesUntilTheEntireAverageIsAvailable() throws {
        let smc = MemorySMC(), client = UUID(), journal = SamplingJournal()
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        let session = try ControlSession(driver: device, journal: journal, uptimeClock: { 0 })
        let source = ControlTemperatureSource(id: SensorCatalog.cpuAverageKey, group: .cpu, keys: ["Tp01", "Tp09"])
        let rule = FanPolicy(fanID: "F0", mode: .sensor, sensorID: source.id, low: 55, high: 85)
        try session.apply([rule], temperatureSources: [source], client: client, uptime: 10, now: Date())
        smc.values.removeValue(forKey: "Tp09")
        session.tick(uptime: 11, now: Date())
        #expect(session.status.owner == nil && journal.fans.isEmpty && smc.values["F0md"]?.bytes == [0])
        #expect(session.status.intentOwner == client && session.status.recoveryReason == .samplingInterrupted)
        smc.writes = []
        session.tick(uptime: 12, now: Date())
        #expect(smc.writes.isEmpty)
        smc.set("Tp01", 90)
        smc.set("Tp09", 88)
        session.tick(uptime: 14, now: Date())
        #expect(session.status.owner == client && smc.number("F0Tg") == 6_000)
    }

    @Test func temporarilyUnavailableKeyAfterPowerRecoveryIsNotCachedForever() throws {
        let smc = MemorySMC(), client = UUID()
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        let session = try ControlSession(driver: device, journal: SamplingJournal())
        let source = ControlTemperatureSource(id: SensorCatalog.cpuAverageKey, group: .cpu, keys: ["Tp01", "Tp09"])
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: source.id, low: 40, high: 80)
        try session.apply([policy], temperatureSources: [source], client: client, uptime: 10, now: Date())
        let writes = smc.writes
        smc.unavailableOnNextRead.insert("Tp09")
        session.tick(uptime: 11, now: Date())
        #expect(smc.reopens == 1 && smc.cachedUnavailable.isEmpty)
        #expect(session.status.owner == client && smc.writes == writes)
    }

    @Test func reconnectingTemperatureReadRechecksFanOwnershipBeforeWriting() throws {
        let smc = MemorySMC(), client = UUID()
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        let session = try ControlSession(driver: device, journal: SamplingJournal())
        let source = ControlTemperatureSource(id: "Tp01", group: .cpu, keys: ["Tp01"])
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: source.id, low: 40, high: 80)
        try session.apply([policy], temperatureSources: [source], client: client, uptime: 10, now: Date())
        smc.transientValues["Tp01"] = ("flt ", [0, 0, 0, 0])
        smc.onReopen = { smc.set("F0Tg", 5_000) }
        session.tick(uptime: 11, now: Date())
        #expect(smc.reopens == 1)
        #expect(session.status.owner == nil && session.status.policies.isEmpty)
        #expect(smc.values["F0md"]?.bytes == [1] && smc.number("F0Tg") == 5_000)
        smc.onReopen = nil
    }

    @Test func invalidPreflightDoesNotClaimSessionOrWriteJournalAndFans() throws {
        let smc = MemorySMC(), journal = SamplingJournal()
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        let session = try ControlSession(driver: device, journal: journal)
        smc.set("Tp09", 0)
        let source = ControlTemperatureSource(id: SensorCatalog.cpuAverageKey, group: .cpu, keys: ["Tp01", "Tp09"])
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: source.id, low: 40, high: 80)
        #expect(throws: SessionError.readingsNotReady) {
            try session.apply([policy], temperatureSources: [source], client: UUID(), uptime: 10, now: Date())
        }
        #expect(session.status.owner == nil && session.status.policies.isEmpty)
        #expect(journal.fans.isEmpty && smc.writes.isEmpty)
        #expect(smc.reads.filter { $0 == "Tp09" }.count == 2)
    }

    @Test func legacyReplyWithoutReadinessFlagRemainsAnOrdinaryFailure() throws {
        let reply = HelperReply(available: true, error: "温度失效")
        let encoded = try JSONEncoder().encode(reply)
        let old = try JSONDecoder().decode(HelperReply.self, from: encoded)
        #expect(old.readingsNotReady == nil && old.error != nil)
        var rejected = reply
        rejected.readingsNotReady = true
        #expect(try JSONDecoder().decode(HelperReply.self, from: JSONEncoder().encode(rejected)).readingsNotReady == true)
    }

    @Test func libraryIOFTTemperatureKeysRemainUsableForControl() throws {
        let smc = MemorySMC()
        // 上游在 Apple Silicon 上确认的 ioft 温度格式，34.20°C。
        smc.values["TG0B"] = ("ioft", [0x33, 0x33, 0x22, 0, 0, 0, 0, 0])
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        let sources = [ControlTemperatureSource(id: "TG0B", group: .other, keys: ["TG0B"])]
        let snapshot = try device.controlSnapshot(temperatureSources: sources)
        #expect(abs((snapshot.sensors[0].celsius ?? 0) - 34.2) < 0.001)
        #expect(SMCCodec.decode(type: "ioft", bytes: [0, 0]) == nil)
        let session = try ControlSession(driver: device, journal: SamplingJournal())
        try session.apply([FanPolicy(fanID: "F0", mode: .sensor, sensorID: "TG0B", low: 30, high: 50)],
                          temperatureSources: sources, client: UUID(), uptime: 10, now: Date())
        #expect(!session.status.policies.isEmpty)
    }

    @Test(arguments: [Double.nan, 6, 130])
    func missingOrInvalidAverageMemberReturnsControlToAutomatic(value: Double) throws {
        let smc = MemorySMC(), journal = SamplingJournal(), client = UUID()
        let device = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        let session = try ControlSession(driver: device, journal: journal)
        let sources = [ControlTemperatureSource(id: SensorCatalog.cpuAverageKey, group: .cpu, keys: ["Tp01", "Tp09"])]
        try session.apply([FanPolicy(fanID: "F0", mode: .sensor, sensorID: SensorCatalog.cpuAverageKey, low: 40, high: 80)],
                          temperatureSources: sources, client: client, uptime: 10, now: Date())
        smc.set("Tp09", value)
        session.tick(uptime: 11, now: Date())
        #expect(session.status.owner == nil)
        #expect(session.status.recoveryReason == .controlFailure)
        #expect(journal.fans.isEmpty)
        #expect(smc.values["F0md"]?.bytes == [0])
    }

    @Test func HIDIsReadOnceOnlyWhenSelectedAndNeverAcceptsMissingMembers() throws {
        let smc = MemorySMC()
        var hidCalls = 0
        let device = SMCDevice(allowWrites: false, connection: smc, monitoringTemperatures: { _ in [] },
                               hidTemperatures: { hidCalls += 1; return [("pACC MTR Temp Sensor1", 65), ("GPU MTR Temp Sensor1", 55)] })
        let sources = [ControlTemperatureSource(id: "pACC MTR Temp Sensor1", group: .cpu, keys: ["pACC MTR Temp Sensor1"])]
        let snapshot = try device.controlSnapshot(temperatureSources: sources)
        #expect(snapshot.sensors.count == 1 && snapshot.sensors[0].celsius == 65)
        #expect(hidCalls == 1)
        let missing = ControlTemperatureSource(id: SensorCatalog.cpuAverageKey, group: .cpu,
                                               keys: ["pACC MTR Temp Sensor1", "missing HID sensor"])
        let invalid = try device.controlSnapshot(temperatureSources: [missing])
        #expect(invalid.sensors[0].celsius == nil && invalid.sensors[0].sampledAt == nil)
    }

    @Test func unconfirmedWritesStillFailAndReadOnlyDriverCannotWrite() throws {
        let smc = MemorySMC()
        let readOnly = SMCDevice(allowWrites: false, connection: smc, monitoringTemperatures: { _ in [] })
        #expect(throws: ControlError.readOnly) { try readOnly.setTarget(fanID: "F0", rpm: 3_000) }
        #expect(smc.reads.isEmpty && smc.writes.isEmpty)
        smc.ignoreWrites = true
        let writable = SMCDevice(allowWrites: true, connection: smc, monitoringTemperatures: { _ in [] })
        #expect(throws: HardwareError.self) { try writable.setTarget(fanID: "F0", rpm: 3_000) }
        #expect(smc.writes == ["F0md"])

        smc.writes = []
        smc.values["F0md"] = ("ui8 ", [1])
        smc.set("F0Tg", 3_000)
        #expect(throws: HardwareError.self) { try writable.restoreAutomatic(fanID: "F0") }
        #expect(smc.writes == ["F0md"] && smc.number("F0Tg") == 3_000)

        smc.writes = []
        #expect(throws: HardwareError.self) { try writable.setTarget(fanID: "F0", rpm: 3_400) }
        #expect(smc.writes == ["F0Tg"] && smc.number("F0Tg") == 3_000)
    }

    @Test(arguments: [(SensorCatalog.cpuAverageKey, SensorGroup.cpu), (SensorCatalog.gpuAverageKey, .gpu),
                      (SensorCatalog.memoryAverageKey, .memory), (SensorCatalog.batteryAverageKey, .battery)])
    func averageSourcesUseLibraryGroupMembersOnly(id: String, group: SensorGroup) throws {
        let now = Date()
        let sensors = [SensorReading(id: id, name: "Average", group: group, celsius: 50, sampledAt: now),
                       SensorReading(id: "T001", name: "Library label", group: group, celsius: 45, sampledAt: now),
                       SensorReading(id: "T002", name: "Library label 2", group: group, celsius: 55, sampledAt: now),
                       SensorReading(id: "T003", name: "Other group", group: .other, celsius: 30, sampledAt: now)]
        let snapshot = HardwareSnapshot(model: "test", chip: "test", source: .live, fans: [], sensors: sensors, timestamp: now)
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .sensor, sensorID: id, low: 40, high: 80) }
        let sources = try ControlTemperatureSource.resolve(policies, in: snapshot)
        #expect(sources == [ControlTemperatureSource(id: id, group: group, keys: ["T001", "T002"])])
        try ControlTemperatureSource.validate(sources, for: policies)
    }
}
