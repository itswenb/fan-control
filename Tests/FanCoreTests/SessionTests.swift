import Foundation
import Testing
@testable import FanCore

private final class MemoryJournal: ControlJournal {
    var fans = Set<String>()
    var failSave = false
    var onSave: (() -> Void)?
    func load() throws -> Set<String> { fans }
    func save(_ fans: Set<String>) throws {
        if failSave { throw CocoaError(.fileWriteOutOfSpace) }
        self.fans = fans
        onSave?()
    }
}

private final class FakeDriver: FanControlDriver {
    var value: HardwareSnapshot
    var failWrite: String?
    var failRestore: String?
    var writes: [String] = []
    var restores: [String] = []
    var requestedSources: [[ControlTemperatureSource]] = []
    var onWrite: ((String) -> Void)?
    var onSnapshot: (([ControlTemperatureSource]) throws -> Void)?
    init(now: Date) {
        value = HardwareSnapshot(model: "test", chip: "test", source: .live,
                                 fans: ["F0", "F1"].map { FanReading(id: $0, name: $0, rpm: 2_000, minimum: 1_200, maximum: 6_000, mode: .automatic, sampledAt: now, controlSupported: true) },
                                 sensors: [SensorReading(id: "T0", name: "T0", group: .other, celsius: 55, sampledAt: now)], timestamp: now)
    }
    func controlSnapshot(temperatureSources: [ControlTemperatureSource]) throws -> HardwareSnapshot {
        requestedSources.append(temperatureSources)
        try onSnapshot?(temperatureSources)
        return value
    }
    func setTarget(fanID: String, rpm: Double) throws {
        writes.append(fanID)
        onWrite?(fanID)
        if failWrite == fanID { throw ControlError.invalidRPM }
        if let index = value.fans.firstIndex(where: { $0.id == fanID }) {
            value.fans[index].mode = .fixed; value.fans[index].target = rpm
        }
    }
    func restoreAutomatic(fanID: String) throws {
        restores.append(fanID)
        if failRestore == fanID { throw ControlError.invalidRPM }
        if let index = value.fans.firstIndex(where: { $0.id == fanID }) { value.fans[index].mode = .automatic }
    }
}

struct SessionTests {
    @Test(arguments: [false, true])
    func sleepReleasesAndWakeOnlyResumesWhileTheSystemStillOwnsTheFans(externalTakeover: Bool) throws {
        let now = Date(), driver = FakeDriver(now: now), client = UUID(), journal = MemoryJournal()
        let session = try ControlSession(driver: driver, journal: journal, clock: { now })
        let policy = FanPolicy(fanID: "F0", mode: .fixed, rpm: 4_000)
        try session.apply([policy], client: client, uptime: 10, now: now)

        session.prepareForSleep()
        session.tick(uptime: 11, now: now)
        #expect(driver.value.fans[0].mode == .automatic && driver.writes == ["F0"])
        #expect(session.status.intentOwner == client && journal.fans.isEmpty)

        if externalTakeover {
            driver.value.fans[0].mode = .fixed
            driver.value.fans[0].target = 5_000
        } else {
            driver.value.fans[0].mode = nil
        }
        session.wakeFromSleep()
        session.tick(uptime: 12, now: now)
        if externalTakeover {
            #expect(session.status.intentOwner == nil && driver.writes == ["F0"])
            #expect(driver.value.fans[0].target == 5_000)
        } else {
            #expect(session.status.intentOwner == client && driver.writes == ["F0"])
            driver.value.fans[0].mode = .automatic
            session.tick(uptime: 14, now: now)
            #expect(session.status.owner == client && driver.writes == ["F0", "F0"])
            #expect(driver.value.fans[0].target == 4_000)
        }
    }

    @Test func selectingSystemDuringSleepCancelsTheWakeIntent() throws {
        let now = Date(), driver = FakeDriver(now: now), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal(), clock: { now })
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 4_000)], client: client, uptime: 10, now: now)
        session.prepareForSleep()
        try session.release(client: client)
        session.wakeFromSleep()
        session.tick(uptime: 12, now: now)
        #expect(session.status.owner == nil && session.status.intentOwner == nil)
        #expect(driver.writes == ["F0"] && driver.value.fans[0].mode == .automatic)
    }

    @Test func sleepDoesNotOverwriteAFanAlreadyTakenOver() throws {
        let now = Date(), driver = FakeDriver(now: now), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal(), clock: { now })
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 4_000)], client: client, uptime: 10, now: now)
        driver.value.fans[0].target = 5_000
        session.prepareForSleep()
        #expect(driver.restores.isEmpty && driver.value.fans[0].target == 5_000)
        #expect(session.status.intentOwner == nil)
    }

    @Test func migratedEmptyJournalWithAnotherModelStartsWithoutRestoringFans() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data(#"{"version":1,"model":"MacBookPro18,3","fans":[]}"#.utf8)
        try original.write(to: url)
        let driver = FakeDriver(now: Date())
        let journal = RecoveryJournal(model: "Mac17,13", url: url)

        let session = try ControlSession(driver: driver, journal: journal)

        #expect(!session.status.recoveryBlocked && driver.restores.isEmpty)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func journalFromCurrentModelRestoresOnlyRecordedFansOnStartup() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data(#"{"version":1,"model":"Mac17,13","fans":["F1"]}"#.utf8)
        try original.write(to: url)
        let driver = FakeDriver(now: Date())
        let journal = RecoveryJournal(model: "Mac17,13", url: url)

        let session = try ControlSession(driver: driver, journal: journal)

        #expect(session.status.recoveryReason == .serviceRestarted && !session.status.recoveryBlocked)
        #expect(driver.restores == ["F1"] && driver.writes.isEmpty)
        #expect(try journal.load().isEmpty)
    }

    @Test(arguments: [
        #"{"version":1,"model":"MacBookPro18,3","fans":["F0"]}"#,
        #"{"version":2,"model":"MacBookPro18,3","fans":[]}"#,
        #"{"version":1,"model":"","fans":[]}"#,
        #"{"version":1,"model":"Mac17,13","fans":["wrong"]}"#
    ])
    func invalidRecoveryJournalStillBlocksStartup(record: String) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data(record.utf8)
        try original.write(to: url)
        let driver = FakeDriver(now: Date())
        let journal = RecoveryJournal(model: "Mac17,13", url: url)

        #expect(throws: ControlError.invalidConfiguration) { try ControlSession(driver: driver, journal: journal) }
        #expect(driver.restores.isEmpty)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func closedConnectionDoesNotPreventPendingAutomaticRecoveryRetries() throws {
        let now = Date(), driver = FakeDriver(now: now), client = UUID(), journal = MemoryJournal()
        let session = try ControlSession(driver: driver, journal: journal)
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: now)
        driver.failRestore = "F0"
        session.disconnected(client: client)
        #expect(session.status.recoveryBlocked)
        driver.failRestore = nil
        session.tick(uptime: 11, now: now, ownerConnected: { false })
        #expect(!session.status.recoveryBlocked && journal.fans.isEmpty)
        #expect(session.status.owner == nil && session.status.intentOwner == nil)
    }

    @Test func switchingPolicyAfterTemporaryPreflightDelayDoesNotNeedGUIResubmission() throws {
        let now = Date(), driver = FakeDriver(now: now), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal(), uptimeClock: { 0 })
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: now)
        driver.onSnapshot = { _ in throw ControlError.samplingInterrupted }
        let desired = [FanPolicy(fanID: "F0", mode: .fixed, rpm: 4_000)]
        #expect(throws: SessionError.readingsNotReady) {
            try session.apply(desired, client: client, uptime: 11, now: now)
        }
        driver.onSnapshot = nil
        session.tick(uptime: 12, now: now)
        #expect(session.status.policies == desired && driver.value.fans[0].target == 4_000)
    }

    @Test func serviceUpdatesSensorPolicyAfterFiveMinutesWithoutGUIMessages() throws {
        let start = Date(), driver = FakeDriver(now: start), client = UUID()
        var now = start
        let session = try ControlSession(driver: driver, journal: MemoryJournal(), clock: { now })
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        try session.apply([policy], temperatureSources: ControlTemperatureSource.resolve([policy], in: driver.value),
                          client: client, uptime: 10, now: now)
        now = start.addingTimeInterval(300)
        driver.value.sensors[0].celsius = 90; driver.value.sensors[0].sampledAt = now
        driver.value.timestamp = now
        session.tick(uptime: 310, now: now)
        #expect(session.status.owner == client && session.status.intentOwner == client)
        #expect(driver.value.fans[0].target == 6_000 && driver.restores.isEmpty)
    }

    @Test func sensorPolicyAnticipatesSustainedHeatingWithoutRequestingEarlyMaximum() throws {
        let start = Date(), driver = FakeDriver(now: start), client = UUID()
        var now = start
        var uptime: TimeInterval = 10
        let session = try ControlSession(driver: driver, journal: MemoryJournal(), clock: { now }, uptimeClock: { uptime })
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 55, high: 85)
        driver.value.sensors[0].celsius = 49
        driver.value.fans[0].minimum = 2_000
        try session.apply([policy], temperatureSources: ControlTemperatureSource.resolve([policy], in: driver.value),
                          client: client, uptime: uptime, now: now)

        func tick(_ temperature: Double, after elapsed: TimeInterval = 1) -> Double? {
            uptime += elapsed
            now = now.addingTimeInterval(elapsed)
            driver.value.sensors[0].celsius = temperature
            driver.value.sensors[0].sampledAt = now
            driver.value.timestamp = now
            session.tick(uptime: uptime, now: now)
            return driver.value.fans[0].target
        }

        #expect(tick(50) == 2_000)
        #expect(tick(51) == 2_000)
        #expect(tick(52, after: 5) == 2_000)
        #expect(tick(53) == 2_000)
        #expect(tick(54) == 2_000)
        let boosted = try #require(tick(77))
        let curveTarget = try #require(PolicyValidator.target(for: policy, fan: driver.value.fans[0], temperature: 79))
        let nearMaximum = try #require(tick(79))
        #expect(boosted < 6_000)
        #expect(nearMaximum > curveTarget && nearMaximum < 6_000)
        #expect(tick(85) == 6_000)
    }

    @Test func sensorPolicyLimitsDescentUsingMonotonicTime() throws {
        let start = Date(), driver = FakeDriver(now: start), client = UUID()
        var now = start
        var uptime: TimeInterval = 10
        let session = try ControlSession(driver: driver, journal: MemoryJournal(), clock: { now }, uptimeClock: { uptime })
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        driver.value.sensors[0].celsius = 80
        try session.apply([policy], temperatureSources: ControlTemperatureSource.resolve([policy], in: driver.value),
                          client: client, uptime: uptime, now: now)

        func tick(temperature: Double, elapsed: TimeInterval, fresh: Bool = true) {
            uptime += elapsed
            if fresh {
                now = now.addingTimeInterval(1)
                driver.value.sensors[0].celsius = temperature
                driver.value.sensors[0].sampledAt = now
                driver.value.timestamp = now
            }
            session.tick(uptime: uptime, now: now)
        }

        tick(temperature: 40, elapsed: 1)
        tick(temperature: 40, elapsed: 0.5, fresh: false)
        tick(temperature: 40, elapsed: 0.5)
        #expect(driver.value.fans[0].target == 6_000)
        tick(temperature: 40, elapsed: 1.5)
        #expect(driver.value.fans[0].target == 5_700)
        tick(temperature: 40, elapsed: 0.25)
        #expect(driver.value.fans[0].target == 5_650)
        tick(temperature: 79.5, elapsed: 0.25)
        #expect((driver.value.fans[0].target ?? 0) > 5_700)
        tick(temperature: 79.8, elapsed: 0.25)
        tick(temperature: 80, elapsed: 0.25)
        #expect(driver.value.fans[0].target == 6_000)

        tick(temperature: 40, elapsed: 1)
        tick(temperature: 40, elapsed: 1)
        tick(temperature: 40, elapsed: 20)
        #expect(driver.value.fans[0].target == 6_000)
        tick(temperature: 40, elapsed: 1)
        #expect(driver.value.fans[0].target == 6_000)
        tick(temperature: 40, elapsed: 1)
        #expect(driver.value.fans[0].target == 5_800)
    }

    @Test func serviceRetriesSamplingWithoutGUIAndUserAutomaticCancelsPendingIntent() throws {
        let start = Date(), driver = FakeDriver(now: start), journal = MemoryJournal(), client = UUID()
        var now = start
        let session = try ControlSession(driver: driver, journal: journal, clock: { now }, uptimeClock: { 0 })
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        let sources = try ControlTemperatureSource.resolve([policy], in: driver.value)
        journal.onSave = { now = start.addingTimeInterval(4) }
        #expect(throws: SessionError.controlSampleExpired) {
            try session.apply([policy], temperatureSources: sources, client: client, uptime: 10, now: start)
        }
        #expect(session.status.owner == nil && session.status.intentOwner == client)
        journal.onSave = nil
        driver.onSnapshot = { _ in throw ControlError.samplingInterrupted }
        for uptime in [11.0, 13, 17, 25] { session.tick(uptime: uptime, now: now) }
        #expect(session.status.intentOwner == client && driver.writes.isEmpty)
        driver.onSnapshot = nil
        driver.value.sensors[0].sampledAt = now; driver.value.timestamp = now
        session.tick(uptime: 41, now: now)
        #expect(session.status.owner == client && driver.writes == ["F0"])
        driver.onSnapshot = { _ in throw ControlError.samplingInterrupted }
        session.tick(uptime: 42, now: now)
        #expect(session.status.intentOwner == client)
        try session.release(client: client)
        driver.onSnapshot = nil
        driver.writes = []
        session.tick(uptime: 500, now: now)
        #expect(session.status.intentOwner == nil && driver.writes.isEmpty)
    }

    @Test func automaticIntentDuringTickPreventsSecondFanWriteAndAnyLaterResume() throws {
        let now = Date(), driver = FakeDriver(now: now), client = UUID(), inbox = LeaseHeartbeatInbox()
        let session = try ControlSession(driver: driver, journal: MemoryJournal())
        inbox.recordFanIntent(1)
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .sensor, sensorID: "T0", low: 40, high: 80) }
        try session.apply(policies, temperatureSources: ControlTemperatureSource.resolve(policies, in: driver.value),
                          client: client, uptime: 10, now: now)
        driver.writes = []
        driver.value.sensors[0].celsius = 90
        driver.value.sensors[0].sampledAt = now.addingTimeInterval(1)
        driver.value.timestamp = now.addingTimeInterval(1)
        driver.onWrite = { id in if id == "F0" { inbox.recordFanIntent(2) } }
        session.tick(uptime: 11, now: now.addingTimeInterval(1), ownerConnected: { inbox.isCurrentFanIntent(1) })
        #expect(driver.writes == ["F0"])
        #expect(session.status.intentOwner == nil && session.status.owner == nil)
        session.tick(uptime: 500, now: now)
        #expect(driver.writes == ["F0"] && Set(driver.restores) == ["F0", "F1"])
    }

    @Test func disconnectedOwnerIsRecoveredEvenWhenTargetDoesNotNeedAnotherWrite() throws {
        let now = Date(), driver = FakeDriver(now: now), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal())
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: now)
        session.tick(uptime: 11, now: now, ownerConnected: { false })
        #expect(session.status.owner == nil && session.status.intentOwner == nil)
        #expect(driver.writes == ["F0"] && driver.restores == ["F0"])
    }

    @Test(arguments: [3.001, 7.3])
    func sampleAgingDuringJournalSaveNeverWritesAndRemainsResumable(delay: TimeInterval) throws {
        let start = Date(), driver = FakeDriver(now: start), journal = MemoryJournal(), client = UUID()
        var now = start
        let session = try ControlSession(driver: driver, journal: journal, clock: { now })
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .sensor, sensorID: "T0", low: 40, high: 80) }
        let sources = try ControlTemperatureSource.resolve(policies, in: driver.value)
        journal.onSave = { now = start.addingTimeInterval(delay) }
        #expect(throws: SessionError.controlSampleExpired) {
            try session.apply(policies, temperatureSources: sources, client: client, uptime: 10, now: start)
        }
        #expect(driver.writes.isEmpty)
        #expect(session.status.recoveryReason == .samplingInterrupted)
        #expect(session.status.recoveryReason?.permitsAutomaticResume == true)
        #expect(!session.status.recoveryBlocked && journal.fans.isEmpty)
        journal.onSave = nil
        driver.value.sensors[0].sampledAt = now
        driver.value.timestamp = now
        try session.apply(policies, temperatureSources: sources, client: client, uptime: 20, now: now)
        #expect(session.status.owner == client && driver.writes == ["F0", "F1"])
    }

    @Test func sampleAgingBeforeTickWriteRestoresAutomaticWithoutPermanentlyStoppingPolicy() throws {
        let start = Date(), driver = FakeDriver(now: start), journal = MemoryJournal(), client = UUID()
        var now = start
        let session = try ControlSession(driver: driver, journal: journal, clock: { now })
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        let sources = try ControlTemperatureSource.resolve([policy], in: driver.value)
        try session.apply([policy], temperatureSources: sources, client: client, uptime: 10, now: now)
        driver.writes = []
        driver.onSnapshot = { _ in now = start.addingTimeInterval(4) }
        session.tick(uptime: 11, now: start)
        #expect(driver.writes.isEmpty && driver.restores == ["F0"])
        #expect(session.status.recoveryReason == .samplingInterrupted && !session.status.recoveryBlocked)
    }

    @Test func expiredSampleCannotResumeUntilAutomaticRecoveryIsConfirmed() throws {
        let start = Date(), driver = FakeDriver(now: start), journal = MemoryJournal(), client = UUID()
        var now = start
        let session = try ControlSession(driver: driver, journal: journal, clock: { now })
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .sensor, sensorID: "T0", low: 40, high: 80) }
        let sources = try ControlTemperatureSource.resolve(policies, in: driver.value)
        journal.onSave = { now = start.addingTimeInterval(4) }
        driver.failRestore = "F1"
        #expect(throws: SessionError.controlSampleExpired) {
            try session.apply(policies, temperatureSources: sources, client: client, uptime: 10, now: start)
        }
        #expect(driver.writes.isEmpty && session.status.recoveryBlocked && journal.fans == ["F1"])
        #expect(throws: SessionError.recoveryRequired) {
            try session.apply(policies, temperatureSources: sources, client: client, uptime: 11, now: now)
        }
        journal.onSave = nil
        driver.failRestore = nil
        session.tick(uptime: 12, now: now)
        #expect(!session.status.recoveryBlocked && session.status.recoveryReason == .samplingInterrupted)
    }

    @Test(arguments: [0, 1, 2])
    func invalidSensorIsNotClassifiedAsAnAgedValidSample(kind: Int) throws {
        let start = Date(), driver = FakeDriver(now: start), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal(), clock: { start })
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        let sources = try ControlTemperatureSource.resolve([policy], in: driver.value)
        try session.apply([policy], temperatureSources: sources, client: client, uptime: 10, now: start)
        if kind == 0 { driver.value.sensors[0].celsius = nil }
        if kind == 1 { driver.value.sensors[0].celsius = .nan }
        if kind == 2 { driver.value.sensors[0].sampledAt = start.addingTimeInterval(10) }
        session.tick(uptime: 11, now: start)
        #expect(session.status.recoveryReason == .controlFailure)
        #expect(session.status.recoveryReason?.permitsAutomaticResume == false)
    }

    @Test func automaticIntentDuringWritePreventsNextFanWrite() throws {
        let driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID(), inbox = LeaseHeartbeatInbox()
        let session = try ControlSession(driver: driver, journal: journal)
        inbox.recordFanIntent(1)
        driver.onWrite = { _ in inbox.recordFanIntent(2) }
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .fixed, rpm: 3_000) }
        #expect(throws: SessionError.notOwner) {
            try session.apply(policies, client: client, uptime: 10, now: Date(),
                              ownerConnected: { inbox.isCurrentFanIntent(1) })
        }
        #expect(driver.writes == ["F0"] && Set(driver.restores) == ["F0", "F1"])
        #expect(session.status.owner == nil && journal.fans.isEmpty)
    }

    @Test func normalTickDoesNotOverwriteAnExternalTarget() throws {
        let driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: Date())
        driver.restores = []
        driver.value.fans[0].target = 4_500
        session.tick(uptime: 11, now: Date())
        #expect(driver.restores.isEmpty)
        #expect(driver.value.fans[0].target == 4_500)
        #expect(session.status.owner == nil && session.status.recoveryReason == .controlFailure)
    }

    @Test func unavailableFanModeDoesNotOverwriteAnUnknownController() throws {
        let driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: Date())
        driver.restores = []
        driver.value.fans[0].mode = nil
        session.tick(uptime: 11, now: Date())
        #expect(driver.restores.isEmpty && journal.fans == ["F0"])
        #expect(session.status.owner == client)
        driver.value.fans[0].mode = .fixed
        session.tick(uptime: 12, now: Date())
        #expect(session.status.owner == client && session.status.message == nil)
    }

    @Test func repeatedMissingFeedbackReturnsControlToSystemWithoutReplay() throws {
        let now = Date(), driver = FakeDriver(now: now), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        let policy = FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)
        try session.apply([policy], client: client, uptime: 10, now: now)
        driver.value.fans[0].target = nil
        for uptime in [11.0, 12.0] { session.tick(uptime: uptime, now: now) }
        #expect(session.status.owner == client && driver.restores.isEmpty)

        driver.value.fans[0].target = 3_000
        session.tick(uptime: 13, now: now)
        driver.value.fans[0].target = nil
        for uptime in [14.0, 15.0] { session.tick(uptime: uptime, now: now) }
        #expect(session.status.owner == client && driver.restores.isEmpty)
        session.tick(uptime: 16, now: now)
        session.tick(uptime: 45, now: now)
        #expect(driver.restores == ["F0"] && driver.writes == ["F0"])
        #expect(session.status.owner == nil && session.status.intentOwner == nil && journal.fans.isEmpty)
        #expect(session.status.recoveryReason == .controlFailure)
    }

    @Test(arguments: [0, 1])
    func missingFeedbackDoesNotConcealExternalTakeover(missing: Int) throws {
        let now = Date(), driver = FakeDriver(now: now), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .fixed, rpm: 3_000) }
        try session.apply(policies, client: client, uptime: 10, now: now)
        driver.value.fans[missing].mode = nil
        driver.value.fans[1 - missing].target = 4_500
        session.tick(uptime: 11, now: now)
        #expect(driver.restores == ["F\(missing)"] && driver.value.fans[1 - missing].target == 4_500)
        #expect(session.status.owner == nil && session.status.intentOwner == nil && journal.fans.isEmpty)
    }

    @Test func thermalPressureDuringFailedRecoveryCancelsPendingIntent() throws {
        let now = Date(), driver = FakeDriver(now: now), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal, uptimeClock: { 0 })
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        let sources = try ControlTemperatureSource.resolve([policy], in: driver.value)
        try session.apply([policy], temperatureSources: sources, client: client, uptime: 10, now: now)
        driver.onSnapshot = { _ in throw ControlError.samplingInterrupted }
        driver.failRestore = "F0"
        session.tick(uptime: 11, now: now)
        #expect(session.status.recoveryBlocked && session.status.intentOwner == client)

        driver.failRestore = nil
        driver.onSnapshot = nil
        session.tick(uptime: 12, now: now, thermalEmergency: true)
        session.tick(uptime: 13, now: now)
        #expect(driver.writes == ["F0"] && journal.fans.isEmpty)
        #expect(session.status.owner == nil && session.status.intentOwner == nil)
        #expect(session.status.recoveryReason == .thermalEmergency)
    }

    @Test func changedAverageMembersRetryEvenWhenPolicyIsUnchanged() throws {
        let now = Date(), driver = FakeDriver(now: now), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal(), uptimeClock: { 0 })
        let average = SensorCatalog.cpuAverageKey
        driver.value.sensors = [SensorReading(id: average, name: "CPU", group: .cpu, celsius: 55, sampledAt: now)]
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: average, low: 40, high: 80)
        let original = [ControlTemperatureSource(id: average, group: .cpu, keys: ["Tp01"])]
        let replacement = [ControlTemperatureSource(id: average, group: .cpu, keys: ["Tp01", "Tp02"])]
        try session.apply([policy], temperatureSources: original, client: client, uptime: 10, now: now)
        driver.onSnapshot = { if $0 == replacement { throw ControlError.samplingInterrupted } }
        #expect(throws: SessionError.readingsNotReady) {
            try session.apply([policy], temperatureSources: replacement, client: client, uptime: 11, now: now)
        }
        driver.onSnapshot = nil
        session.tick(uptime: 12, now: now)
        session.tick(uptime: 13, now: now)
        #expect(driver.requestedSources.suffix(3) == [original, replacement, replacement])
        #expect(session.status.owner == client)
    }

    @Test func externalTakeoverPreventsMaximumFallbackAndAutomaticResume() throws {
        let driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        let sources = try ControlTemperatureSource.resolve([policy], in: driver.value)
        try session.apply([policy], temperatureSources: sources, client: client, uptime: 10, now: Date())
        driver.writes = []
        driver.onSnapshot = { sources in
            if !sources.isEmpty { throw ControlError.samplingInterrupted }
            driver.value.fans[0].target = 4_000
        }
        session.tick(uptime: 11, now: Date())
        #expect(driver.writes.isEmpty && journal.fans.isEmpty)
        #expect(session.status.owner == nil && session.status.recoveryReason == .controlFailure)
        driver.onSnapshot = nil
    }

    @Test func failedMaximumFallbackRestoresAllFansWithoutAutomaticResume() throws {
        let driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .sensor, sensorID: "T0", low: 40, high: 80) }
        let sources = try ControlTemperatureSource.resolve(policies, in: driver.value)
        try session.apply(policies, temperatureSources: sources, client: client, uptime: 10, now: Date())
        driver.writes = []
        driver.failWrite = "F1"
        driver.onSnapshot = { sources in if !sources.isEmpty { throw ControlError.samplingInterrupted } }
        session.tick(uptime: 11, now: Date())
        #expect(driver.writes == ["F0", "F1"])
        #expect(Set(driver.restores) == ["F0", "F1"] && journal.fans.isEmpty)
        #expect(session.status.owner == nil && session.status.recoveryReason == .controlFailure)
    }

    @Test func disconnectDuringMaximumFallbackStopsFurtherWritesAndRestoresAllFans() throws {
        let driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .sensor, sensorID: "T0", low: 40, high: 80) }
        let sources = try ControlTemperatureSource.resolve(policies, in: driver.value)
        try session.apply(policies, temperatureSources: sources, client: client, uptime: 10, now: Date())
        var connected = true
        driver.writes = []
        driver.onSnapshot = { sources in if !sources.isEmpty { throw ControlError.samplingInterrupted } }
        driver.onWrite = { _ in connected = false }
        session.tick(uptime: 11, now: Date(), ownerConnected: { connected })
        #expect(driver.writes == ["F0"])
        #expect(Set(driver.restores) == ["F0", "F1"] && journal.fans.isEmpty)
        #expect(session.status.owner == nil && session.status.recoveryReason == .disconnected)
    }

    @Test func connectedServiceKeepsFixedPolicyWithoutGUIRequests() throws {
        let driver = FakeDriver(now: Date()), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal())
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 2_000)], client: client, uptime: 10, now: Date())
        session.tick(uptime: 18.9, now: Date())
        #expect(session.status.owner == client)
        session.tick(uptime: 29.1, now: Date())
        #expect(session.status.owner == client && session.status.recoveryReason == nil)
        #expect(driver.writes == ["F0"] && driver.restores.isEmpty)
    }

    @Test func slowWriteNeverAppliesAnotherFansStaleTemperature() async throws {
        let result: (Bool, [String], Set<String>, Bool, Bool) = try await withCheckedThrowingContinuation { continuation in
            // 在独立线程模拟阻塞，避免饿死其他并发测试。 / Simulate blocking on a separate thread without starving concurrent tests.
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
                    let session = try ControlSession(driver: driver, journal: journal)
                    let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .sensor, sensorID: "T0", low: 40, high: 80) }
                    let sources = try ControlTemperatureSource.resolve(policies, in: driver.value)
                    driver.onWrite = { id in if id == "F0" { Thread.sleep(forTimeInterval: 3.1) } }
                    var stale = false
                    do { try session.apply(policies, temperatureSources: sources, client: client, uptime: 10, now: now) }
                    catch SessionError.confirmedWriteStale { stale = true }
                    continuation.resume(returning: (stale, driver.writes, Set(driver.restores), journal.fans.isEmpty,
                                                    session.status.owner == nil && session.status.recoveryReason == .postWriteStale))
                } catch { continuation.resume(throwing: error) }
            }
        }
        #expect(result.0)
        #expect(result.1 == ["F0"])
        #expect(result.2 == ["F0", "F1"] && result.3)
        #expect(result.4)
    }

    @Test(arguments: [false, true])
    func slowConfirmedWriteRechecksBothFansAndRecalculatesFromFreshHeat(takeover: Bool) throws {
        let start = Date(), driver = FakeDriver(now: start), journal = MemoryJournal(), client = UUID()
        var now = start
        let session = try ControlSession(driver: driver, journal: journal, clock: { now })
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .sensor, sensorID: "T0", low: 55, high: 85) }
        let sources = try ControlTemperatureSource.resolve(policies, in: driver.value)
        try session.apply(policies, temperatureSources: sources, client: client, uptime: 10, now: now)
        driver.writes = []
        let tickStart = start.addingTimeInterval(1)
        now = tickStart
        driver.value.sensors[0].sampledAt = now
        driver.value.sensors[0].celsius = 70
        driver.onWrite = { id in
            if id == "F0", now == tickStart { now = tickStart.addingTimeInterval(3.2) }
        }
        driver.onSnapshot = { [unowned driver] requested in
            guard now != tickStart, !requested.isEmpty else { return }
            driver.value.timestamp = now
            driver.value.sensors[0].celsius = 90
            driver.value.sensors[0].sampledAt = now
            for index in driver.value.fans.indices { driver.value.fans[index].controlSampledAt = now }
            if takeover { driver.value.fans[1].target = 4_500 }
        }
        session.tick(uptime: 11, now: tickStart)
        if takeover {
            #expect(driver.writes == ["F0"] && driver.restores == ["F0"])
            #expect(driver.value.fans[1].target == 4_500 && session.status.intentOwner == nil)
        } else {
            #expect(driver.restores.isEmpty && journal.fans == ["F0", "F1"])
            #expect(session.status.owner == client && session.status.policies == policies)
            #expect(driver.writes == ["F0", "F0", "F1"])
            #expect(driver.value.fans.allSatisfy { $0.target == 6_000 })
        }
    }

    @Test(arguments: [true, false])
    func slowWriteRefreshStopsAfterOneAttemptAndHonorsCancellation(cancel: Bool) throws {
        let start = Date(), driver = FakeDriver(now: start), journal = MemoryJournal(), client = UUID()
        var now = start
        var connected = true
        let session = try ControlSession(driver: driver, journal: journal, clock: { now })
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .sensor, sensorID: "T0", low: 55, high: 85) }
        let sources = try ControlTemperatureSource.resolve(policies, in: driver.value)
        try session.apply(policies, temperatureSources: sources, client: client, uptime: 10, now: now)
        driver.writes = []
        driver.requestedSources = []
        driver.onSnapshot = { [unowned driver] _ in
            let index = driver.requestedSources.count
            if index > 2 { throw ControlError.invalidConfiguration }
            if index == 2 && cancel { connected = false }
            driver.value.sensors[0].sampledAt = now
            driver.value.sensors[0].celsius = index == 1 ? 65 : 75
            driver.value.timestamp = now
            for index in driver.value.fans.indices { driver.value.fans[index].controlSampledAt = now }
        }
        driver.onWrite = { _ in now = now.addingTimeInterval(4) }
        now = start.addingTimeInterval(1)
        session.tick(uptime: 11, now: now, ownerConnected: { connected })
        #expect(driver.requestedSources == [sources, sources])
        #expect(driver.writes == (cancel ? ["F0"] : ["F0", "F0"]))
        #expect(Set(driver.restores) == ["F0", "F1"] && journal.fans.isEmpty)
        #expect(session.status.owner == nil)
        #expect(session.status.recoveryReason == (cancel ? .disconnected : .postWriteStale))
        #expect(session.status.intentOwner == (cancel ? nil : client))
    }

    @Test func interruptedTemperatureReadCannotReviveCancelledIntent() throws {
        let now = Date(), driver = FakeDriver(now: now), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal())
        let rule = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 55, high: 85)
        let sources = try ControlTemperatureSource.resolve([rule], in: driver.value)
        try session.apply([rule], temperatureSources: sources, client: client, uptime: 10, now: now)
        var current = true
        driver.onSnapshot = { keys in
            if !keys.isEmpty {
                current = false
                throw ControlError.temperatureReadInterrupted
            }
        }
        session.tick(uptime: 11, now: now, ownerConnected: { current })
        #expect(session.status.intentOwner == nil && session.status.owner == nil)
        #expect(driver.restores == ["F0"] && driver.writes == ["F0"])
    }

    @Test(arguments: [7.3, 25.54])
    func confirmedSlowWriteRestoresBothFansAndAllowsFreshRetry(delay: TimeInterval) throws {
        let start = Date(), driver = FakeDriver(now: start), journal = MemoryJournal(), client = UUID()
        var now = start
        let session = try ControlSession(driver: driver, journal: journal, clock: { now })
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .sensor, sensorID: "T0", low: 40, high: 80) }
        let sources = try ControlTemperatureSource.resolve(policies, in: driver.value)
        try session.apply(policies, temperatureSources: sources, client: client, uptime: 10, now: start)
        driver.writes = []
        driver.value.sensors[0].celsius = 75
        now = start.addingTimeInterval(1)
        driver.value.sensors[0].sampledAt = now; driver.value.timestamp = now
        driver.onWrite = { _ in now = start.addingTimeInterval(1 + delay) }
        session.tick(uptime: 11, now: now)
        #expect(driver.writes == ["F0"])
        #expect(Set(driver.restores) == ["F0", "F1"] && journal.fans.isEmpty)
        #expect(session.status.recoveryReason == .postWriteStale && !session.status.recoveryBlocked)
        driver.onWrite = nil
        driver.value.sensors[0].sampledAt = now
        driver.value.timestamp = now
        try session.apply(policies, temperatureSources: sources, client: client, uptime: 20, now: now)
        #expect(session.status.owner == client && session.status.policies == policies)
    }

    @Test func slowConfirmedMaximumRetainsControlOnlyAfterFreshFanReadback() throws {
        let start = Date(), driver = FakeDriver(now: start), client = UUID()
        var now = start
        let session = try ControlSession(driver: driver, journal: MemoryJournal(), clock: { now })
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        let sources = try ControlTemperatureSource.resolve([policy], in: driver.value)
        try session.apply([policy], temperatureSources: sources, client: client, uptime: 10, now: start)
        driver.value.sensors[0].celsius = 90
        now = start.addingTimeInterval(1)
        driver.value.sensors[0].sampledAt = now; driver.value.timestamp = now
        driver.onWrite = { _ in now = start.addingTimeInterval(8.3) }
        driver.onSnapshot = { sources in
            if sources.isEmpty { driver.value.fans[0].controlSampledAt = now }
        }
        session.tick(uptime: 11, now: now)
        #expect(session.status.owner == client && driver.restores.isEmpty)
        #expect(driver.value.fans[0].target == 6_000 && session.status.message?.contains("全速") == true)
        #expect(driver.requestedSources.last == [])
    }

    @Test func failedSlowWriteIsNotClassifiedAsSafeToRetry() throws {
        let start = Date(), driver = FakeDriver(now: start), client = UUID()
        var now = start
        let session = try ControlSession(driver: driver, journal: MemoryJournal(), clock: { now })
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        let sources = try ControlTemperatureSource.resolve([policy], in: driver.value)
        try session.apply([policy], temperatureSources: sources, client: client, uptime: 10, now: start)
        driver.value.sensors[0].celsius = 75
        driver.failWrite = "F0"
        now = start.addingTimeInterval(1)
        driver.value.sensors[0].sampledAt = now; driver.value.timestamp = now
        driver.onWrite = { _ in now = start.addingTimeInterval(8.3) }
        session.tick(uptime: 11, now: now)
        #expect(session.status.recoveryReason == .controlFailure && session.status.recoveryReason?.permitsAutomaticResume == false)
    }

    @Test func unconfirmedAutomaticRecoveryBlocksRetryAfterConfirmedSlowWrite() throws {
        let start = Date(), driver = FakeDriver(now: start), journal = MemoryJournal(), client = UUID()
        var now = start
        let session = try ControlSession(driver: driver, journal: journal, clock: { now })
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .sensor, sensorID: "T0", low: 40, high: 80) }
        let sources = try ControlTemperatureSource.resolve(policies, in: driver.value)
        driver.onWrite = { _ in now = start.addingTimeInterval(7.3) }
        driver.failRestore = "F1"
        #expect(throws: SessionError.confirmedWriteStale) {
            try session.apply(policies, temperatureSources: sources, client: client, uptime: 10, now: start)
        }
        #expect(session.status.recoveryBlocked && journal.fans == ["F1"])
        #expect(throws: SessionError.recoveryRequired) {
            try session.apply(policies, temperatureSources: sources, client: client, uptime: 11, now: start)
        }
        driver.failRestore = nil
        session.tick(uptime: 12, now: now)
        #expect(!session.status.recoveryBlocked && session.status.recoveryReason == .postWriteStale && journal.fans.isEmpty)
    }

    @Test(arguments: [false, true])
    func externalTakeoverDuringSlowMaximumIsNeverOverwritten(journalFails: Bool) throws {
        let start = Date(), driver = FakeDriver(now: start), journal = MemoryJournal(), client = UUID()
        var now = start
        let session = try ControlSession(driver: driver, journal: journal, clock: { now })
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        let sources = try ControlTemperatureSource.resolve([policy], in: driver.value)
        try session.apply([policy], temperatureSources: sources, client: client, uptime: 10, now: start)
        now = start.addingTimeInterval(1)
        driver.value.sensors[0].celsius = 90
        driver.value.sensors[0].sampledAt = now; driver.value.timestamp = now
        driver.onWrite = { _ in now = start.addingTimeInterval(8.3) }
        driver.onSnapshot = { sources in
            if sources.isEmpty {
                driver.value.fans[0].target = 4_000
                journal.failSave = journalFails
            }
        }
        session.tick(uptime: 11, now: now)
        #expect(driver.restores.isEmpty && driver.value.fans[0].target == 4_000)
        #expect(session.status.recoveryReason == .controlFailure)
        if journalFails {
            #expect(session.status.recoveryBlocked)
            journal.failSave = false
            session.tick(uptime: 12, now: now)
        }
        #expect(!session.status.recoveryBlocked && journal.fans.isEmpty && driver.restores.isEmpty)
        driver.onSnapshot = nil
    }

    @Test func sensorPolicyKeepsOnlySelectedSourcesAndRejectsUnrelatedSourcesBeforeReading() throws {
        let now = Date(), driver = FakeDriver(now: Date()), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal())
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        let sources = try ControlTemperatureSource.resolve([policy], in: driver.value)
        #expect(throws: ControlError.missingSensor) { try session.apply([policy], client: client, uptime: 10, now: now) }
        #expect(driver.requestedSources.isEmpty && driver.writes.isEmpty)
        try session.apply([policy], temperatureSources: sources, client: client, uptime: 10, now: now)
        session.tick(uptime: 11, now: now.addingTimeInterval(1))
        #expect(driver.requestedSources == [sources, sources])
        #expect(driver.writes == ["F0"])
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 12, now: now)
        #expect(driver.requestedSources.last?.isEmpty == true)
    }

    @Test func unsupportedFanIsRejectedBeforeAnyWriteOrJournalChange() throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal()
        driver.value.fans[1].controlSupported = false
        let session = try ControlSession(driver: driver, journal: journal)
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .fixed, rpm: 3_000) }
        #expect(throws: ControlError.unsupportedFan) { try session.apply(policies, client: UUID(), uptime: 10, now: now) }
        #expect(driver.writes.isEmpty)
        #expect(driver.restores.isEmpty)
        #expect(journal.fans.isEmpty)
        #expect(session.status.owner == nil)
    }

    @Test func thirdFanCanBeControlledAndRecoveredAfterRestart() throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        driver.value.fans.append(FanReading(id: "F2", name: "Fan 3", rpm: 2_000, minimum: 0, maximum: 6_000,
                                           mode: .automatic, sampledAt: now, controlSupported: true))
        let session = try ControlSession(driver: driver, journal: journal)
        try session.apply([FanPolicy(fanID: "F2", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: now)
        #expect(driver.writes == ["F2"])
        #expect(journal.fans == ["F2"])
        // 重新启动服务时即使转速范围暂时丢失，也必须尝试恢复已接管的风扇。
        driver.value.fans[2].maximum = nil
        driver.value.fans[2].controlSupported = false
        let restarted = try ControlSession(driver: driver, journal: journal)
        #expect(driver.restores == ["F2"])
        #expect(journal.fans.isEmpty)
        #expect(!restarted.status.recoveryBlocked)
    }

    @Test func cancelledRemovalReenablesControlWithoutLettingAnotherClientCancelIt() throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        let policies = [FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)]
        try session.apply(policies, client: client, uptime: 10, now: now)
        try session.prepareRemoval(client: client)
        #expect(driver.value.fans[0].mode == .automatic)
        #expect(session.preparingRemoval)
        #expect(throws: (any Error).self) { try session.apply(policies, client: client, uptime: 11, now: now) }
        #expect(throws: (any Error).self) { try session.cancelRemoval(client: UUID()) }
        try session.cancelRemoval(client: client)
        try session.apply(policies, client: client, uptime: 12, now: now)
        #expect(driver.value.fans[0].mode == .fixed)
        try session.prepareRemoval(client: client)
        session.disconnected(client: client)
        #expect(!session.preparingRemoval)
        try session.apply(policies, client: UUID(), uptime: 13, now: now)
    }

    @Test func secondFanFailureRestoresAllTouchedFans() throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal()
        let session = try ControlSession(driver: driver, journal: journal)
        driver.failWrite = "F1"
        let policies = ["F0", "F1"].map { FanPolicy(fanID: $0, mode: .fixed, rpm: 3_000) }
        #expect(throws: ControlError.invalidRPM) { try session.apply(policies, client: UUID(), uptime: 10, now: now) }
        #expect(Set(driver.restores) == ["F0", "F1"])
        #expect(session.status.policies.isEmpty)
        #expect(journal.fans.isEmpty)
    }

    @Test func lostClientRestoresAndRejectsConcurrentOwner() throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        let policies = [FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)]
        try session.apply(policies, client: client, uptime: 10, now: now)
        #expect(throws: (any Error).self) { try session.apply(policies, client: UUID(), uptime: 11, now: now) }
        session.tick(uptime: 26, now: now.addingTimeInterval(16), ownerConnected: { false })
        #expect(session.status.owner == nil)
        #expect(driver.restores == ["F0"])
        #expect(session.status.recoveryReason == .disconnected)
    }

    @Test(arguments: [3.001, 3.5, 10.0])
    func delayedFixedCheckKeepsConfirmedPolicyWhileConnected(gap: Double) throws {
        let now = Date(), driver = FakeDriver(now: Date()), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal())
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: now)
        session.tick(uptime: 10 + gap, now: now.addingTimeInterval(gap))
        #expect(session.status.recoveryReason == nil)
        #expect(session.status.owner == client)
        #expect(driver.restores.isEmpty)
        #expect(driver.writes == ["F0"])
    }

    @Test func delayedTemperatureCheckUsesFreshSampleWithoutRestoringOrReapplying() throws {
        let now = Date(), driver = FakeDriver(now: Date()), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal())
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        let sources = try ControlTemperatureSource.resolve([policy], in: driver.value)
        try session.apply([policy], temperatureSources: sources, client: client, uptime: 10, now: now)
        let resumedAt = now.addingTimeInterval(3.5)
        driver.value.sensors[0].celsius = 75
        driver.value.sensors[0].sampledAt = resumedAt
        driver.value.timestamp = resumedAt
        session.tick(uptime: 13.5, now: resumedAt)
        #expect(session.status.owner == client)
        #expect(session.status.recoveryReason == nil)
        #expect(driver.restores.isEmpty)
        #expect(driver.value.fans[0].target?.rounded() == 5_129)
    }

    @Test(arguments: [true, false])
    func delayedCheckStillStopsOnThermalPressureOrExternalControl(thermal: Bool) throws {
        let now = Date(), driver = FakeDriver(now: Date()), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal())
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: now)
        if !thermal { driver.value.fans[0].target = 4_000 }
        session.tick(uptime: 13.5, now: now.addingTimeInterval(3.5), thermalEmergency: thermal)
        #expect(session.status.owner == nil)
        #expect(session.status.recoveryReason == (thermal ? .thermalEmergency : .controlFailure))
        #expect(driver.restores == (thermal ? ["F0"] : []))
        #expect(driver.writes == ["F0"])
    }

    @Test func unchangedTargetsStillDetectExternalChangesWithoutRepeatedWrites() throws {
        let now = Date(), driver = FakeDriver(now: Date()), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal())
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: now)
        session.tick(uptime: 11, now: now.addingTimeInterval(1))
        #expect(driver.writes == ["F0"])
        driver.value.fans[0].target = 4_000
        session.tick(uptime: 12, now: now.addingTimeInterval(2))
        #expect(driver.writes == ["F0"])
        #expect(driver.restores.isEmpty)
        #expect(session.status.recoveryReason == .controlFailure)
    }

    @Test(arguments: [true, false])
    func disconnectDuringSafetyRecoveryPreservesOriginalReason(thermal: Bool) throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: now)
        driver.failRestore = "F0"
        if !thermal { driver.value.fans[0].target = 4_000 }
        session.tick(uptime: 11, now: now, thermalEmergency: thermal)
        #expect(session.status.recoveryBlocked == thermal)
        session.disconnected(client: client)
        #expect(session.status.recoveryReason == (thermal ? .thermalEmergency : .controlFailure))
        #expect(driver.restores == (thermal ? ["F0"] : []))
        driver.failRestore = nil
        session.tick(uptime: 12, now: now)
        #expect(!session.status.recoveryBlocked && session.status.owner == nil)
        #expect(session.status.recoveryReason?.permitsAutomaticResume == false)
        #expect(journal.fans.isEmpty)
    }

    @Test func sameTargetIsWrittenAgainAfterExplicitAutomatic() throws {
        let now = Date(), driver = FakeDriver(now: Date()), client = UUID()
        let session = try ControlSession(driver: driver, journal: MemoryJournal())
        let fixed = FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)
        try session.apply([fixed], client: client, uptime: 10, now: now)
        try session.apply([FanPolicy(fanID: "F0", mode: .automatic)], client: client, uptime: 11, now: now.addingTimeInterval(1))
        try session.apply([fixed], client: client, uptime: 12, now: now.addingTimeInterval(2))
        #expect(driver.writes == ["F0", "F0"])
        #expect(driver.value.fans[0].mode == .fixed)
        #expect(driver.value.fans[0].target == 3_000)
    }

    @Test func recoveryFailureBlocksNewControlAndRetainsJournal() throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        let policies = [FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)]
        try session.apply(policies, client: client, uptime: 10, now: now)
        driver.failRestore = "F0"
        session.disconnected(client: client)
        #expect(session.status.pendingRecovery == ["F0"])
        #expect(journal.fans == ["F0"])
        #expect(throws: (any Error).self) { try session.apply(policies, client: client, uptime: 11, now: now) }
        driver.failRestore = nil
        session.tick(uptime: 12, now: now.addingTimeInterval(2))
        #expect(session.status.pendingRecovery.isEmpty)
        #expect(journal.fans.isEmpty)
    }

    @Test func restartRecoversJournalAndAgedSensorAllowsSafeResampling() throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        journal.fans = ["F1"]
        let session = try ControlSession(driver: driver, journal: journal)
        #expect(session.status.recoveryReason == .serviceRestarted)
        #expect(session.status.recoveryReason?.permitsAutomaticResume == false)
        #expect(driver.restores == ["F1"])
        let policy = FanPolicy(fanID: "F0", mode: .sensor, sensorID: "T0", low: 40, high: 80)
        try session.apply([policy], temperatureSources: ControlTemperatureSource.resolve([policy], in: driver.value),
                          client: client, uptime: 10, now: now)
        session.tick(uptime: 12, now: now.addingTimeInterval(4))
        #expect(session.status.owner == nil)
        #expect(driver.restores.last == "F0")
        #expect(session.status.recoveryReason == .samplingInterrupted)
        #expect(session.status.message == SessionError.controlSampleExpired.localizedDescription)
    }

    @Test func externalControllerIsNotTakenOver() throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal()
        driver.value.fans[0].mode = .fixed
        let session = try ControlSession(driver: driver, journal: journal)
        #expect(throws: (any Error).self) {
            try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: UUID(), uptime: 0, now: now)
        }
        #expect(driver.writes.isEmpty)
        #expect(driver.restores.isEmpty)
    }

    @Test func automaticPresetCannotClaimToRestoreAnExternalController() throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal()
        driver.value.fans[0].mode = .fixed
        let session = try ControlSession(driver: driver, journal: journal)
        #expect(throws: (any Error).self) {
            try session.apply([FanPolicy(fanID: "F0", mode: .automatic)], client: UUID(), uptime: 0, now: now)
        }
        #expect(driver.restores.isEmpty)
        #expect(driver.value.fans[0].mode == .fixed)
        #expect(session.status.owner == nil)
    }

    @Test func externalTargetChangeStopsWritingEvenWhenModeStaysFixed() throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        try session.apply([FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)], client: client, uptime: 10, now: now)
        driver.value.fans[0].target = 4_000
        session.tick(uptime: 11, now: now.addingTimeInterval(1))
        #expect(driver.writes == ["F0"])
        #expect(driver.restores.isEmpty)
        #expect(session.status.owner == nil)
    }

    @Test func fullDiskPreventsControlAndBlocksUntilRecoveryJournalIsCleared() throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal(), client = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        let policies = [FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)]
        journal.failSave = true
        #expect(throws: (any Error).self) { try session.apply(policies, client: client, uptime: 10, now: now) }
        #expect(driver.writes.isEmpty)
        journal.failSave = false
        try session.apply(policies, client: client, uptime: 10, now: now)
        journal.failSave = true
        session.disconnected(client: client)
        #expect(driver.restores == ["F0"])
        #expect(session.status.recoveryBlocked)
        #expect(journal.fans == ["F0"])
        #expect(throws: (any Error).self) { try session.apply(policies, client: client, uptime: 11, now: now) }
        journal.failSave = false
        try session.release(client: UUID())
        #expect(!session.status.recoveryBlocked)
        #expect(journal.fans.isEmpty)
    }

    @Test func expiredConnectionCannotCancelAnotherConnectionsIntent() throws {
        let now = Date(), driver = FakeDriver(now: Date()), journal = MemoryJournal(), first = UUID(), second = UUID()
        let session = try ControlSession(driver: driver, journal: journal)
        let policies = [FanPolicy(fanID: "F0", mode: .fixed, rpm: 3_000)]
        try session.apply(policies, client: first, uptime: 10, now: now)
        session.disconnected(client: first)
        try session.apply(policies, client: second, uptime: 11, now: now)
        session.disconnected(client: first)
        #expect(session.status.owner == second)
        session.tick(uptime: 27, now: now.addingTimeInterval(16))
        #expect(session.status.owner == second && session.status.intentOwner == second)
    }
}
