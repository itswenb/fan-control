import Foundation
import Testing
import FanCore
@testable import FanAppModel

@MainActor
private final class FakeSleepLights: LidBacklightManaging {
    var failPreparation = false
    var failure: (@MainActor (String) -> Void)?
    func prepare() async throws { if failPreparation { throw SleepLightingError.unavailable } }
    func start(onFailure: @escaping @MainActor (String) -> Void) { failure = onFailure }
    func stop() async throws { failure = nil }
}

@MainActor
private final class FakeSleepService: ControlServiceConnection {
    var bundled = true
    var signed = true
    var installed = true
    var onDisconnect: (() -> Void)?
    var active = false
    var ownedByAnotherClient = false
    var failAfterEnable = false
    var failDisable = false
    var heartbeats = 0
    var unavailableHeartbeats = 0
    var statusError: HelperClientError?
    var recoveryPending = false
    var recoveryReason: SleepRecoveryReason?
    var holdEnable = false
    var enableContinuation: CheckedContinuation<Void, Never>?
    var operations: [HelperRequest.Operation] = []
    var onRequest: ((HelperRequest.Operation) -> Void)?
    let client = UUID()
    func register() async throws { installed = true }
    func unregister(connectionFailed: Bool) async throws { installed = false }
    func disconnect() { active = false; recoveryReason = .disconnected; onDisconnect?() }
    func request(_ request: HelperRequest) async throws -> HelperReply {
        operations.append(request.operation)
        onRequest?(request.operation)
        switch request.operation {
        case .sleepStatus:
            if let statusError { throw statusError }
        case .sleepEnable:
            if holdEnable { await withCheckedContinuation { enableContinuation = $0 } }
            if ownedByAnotherClient { throw SleepInhibitionError.busy }
            active = true
            recoveryReason = nil
            if failAfterEnable { throw HelperClientError.timeout }
        case .sleepDisable:
            if ownedByAnotherClient { throw SleepInhibitionError.busy }
            if failDisable { throw HelperClientError.timeout }
            active = false
        case .sleepHeartbeat:
            heartbeats += 1
            if unavailableHeartbeats > 0 { unavailableHeartbeats -= 1; throw HelperClientError.stateUnavailable }
        default: break
        }
        var reply = HelperReply(available: false)
        reply.sleepStatus = SleepInhibitionStatus(available: true, owner: active ? client : nil, active: active,
                                                 recoveryPending: recoveryPending, recoveryReason: recoveryReason)
        if request.operation == .sleepDiagnostics { reply.sleepDiagnostics = "persisted helper: restore.failed code=42" }
        reply.ownsSession = active && !ownedByAnotherClient
        return reply
    }
}

private actor EmptyHardware: HardwareSampling {
    func sample() async throws -> HardwareSnapshot {
        HardwareSnapshot(model: "NoFans", chip: "test", source: .live, fans: [], sensors: [], timestamp: Date())
    }
    func reset() async {}
}

@MainActor
private final class FakeIdleSleepAssertions {
    var events: [String] = []
    var failAcquire = false

    var driver: IdleSleepAssertion {
        IdleSleepAssertion(acquire: {
            self.events.append("acquire")
            if self.failAcquire { throw SleepInhibitionError.unavailable }
            return 42
        }, release: { id in
            self.events.append("release \(id)")
        })
    }
}

@MainActor
struct SleepControllerTests {
    @Test func keepAwakeWorksWithoutHelperAndReleasesOnStop() async throws {
        let service = FakeSleepService(), idle = FakeIdleSleepAssertions()
        service.installed = false
        service.bundled = false
        try await withStore(service: service, idle: idle) { store in
            await store.setSleepMode(.keepAwake)
            await store.setSleepMode(.keepAwake)
            service.disconnect()
            store.suspend()
            store.resume()
            #expect(store.sleepMode == .keepAwake)
            #expect(!service.installed && service.operations.isEmpty)
            #expect(idle.events == ["acquire"])

            await store.setSleepMode(.off)
            #expect(store.sleepMode == .off)
            await store.setSleepMode(.keepAwake)
            store.stop()
            #expect(store.sleepMode == .off)
            #expect(idle.events == ["acquire", "release 42", "acquire", "release 42"])
        }
    }

    @Test func keepAwakeAndClosedLidAreMutuallyExclusive() async throws {
        let service = FakeSleepService(), idle = FakeIdleSleepAssertions()
        service.onRequest = { operation in
            if operation == .sleepEnable || operation == .sleepDisable {
                #expect(idle.events.last == "release 42")
            }
        }
        try await withStore(service: service, idle: idle) { store in
            await store.setSleepMode(.keepAwake)
            await store.setSleepMode(.includingClosedLid)
            #expect(store.sleepMode == .includingClosedLid && service.active)
            #expect(idle.events == ["acquire", "release 42"])

            service.failDisable = true
            await store.setSleepMode(.keepAwake)
            #expect(store.sleepMode == .includingClosedLid && service.active)
            #expect(idle.events == ["acquire", "release 42"])
            #expect(store.sleepActionError != nil)

            service.failDisable = false
            await store.setSleepMode(.keepAwake)
            #expect(store.sleepMode == .keepAwake && !service.active)
            #expect(idle.events == ["acquire", "release 42", "acquire"])
        }
    }

    @Test func rejectedClosedLidAttemptRestoresKeepAwakeAfterCompensation() async throws {
        let service = FakeSleepService(), idle = FakeIdleSleepAssertions()
        service.failAfterEnable = true
        try await withStore(service: service, idle: idle) { store in
            await store.setSleepMode(.keepAwake)
            await store.setSleepMode(.includingClosedLid)
            #expect(store.sleepMode == .keepAwake && !service.active)
            #expect(store.sleepActionError != nil)
            #expect(service.operations == [.sleepEnable, .sleepDisable])
            #expect(idle.events == ["acquire", "release 42", "acquire"])
        }
    }

    @Test func failedIdleAssertionDoesNotClaimKeepAwake() async throws {
        let service = FakeSleepService(), idle = FakeIdleSleepAssertions()
        idle.failAcquire = true
        try await withStore(service: service, idle: idle) { store in
            await store.setSleepMode(.keepAwake)
            #expect(store.sleepMode == .off)
            #expect(store.sleepActionError != nil && service.operations.isEmpty)
        }
    }

    private func withStore(service: FakeSleepService, idle: FakeIdleSleepAssertions,
                           run: (AppStore) async throws -> Void) async throws {
        let suite = "SleepControllerTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = AppStore(defaults: defaults, storageDirectory: directory, reader: EmptyHardware(),
                             helper: service, sleepLights: FakeSleepLights(), idleSleepAssertion: idle.driver)
        defer {
            store.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        try await run(store)
    }

    @Test(arguments: [HelperClientError.timeout, .stateUnavailable])
    func idleStartupDelayNeverClaimsOrWarnsAboutSleepPrevention(error: HelperClientError) async throws {
        let service = FakeSleepService(), idle = FakeIdleSleepAssertions()
        service.statusError = error
        try await withStore(service: service, idle: idle) { store in
            store.sleepControl.start()
            try await waitUntil { service.operations.contains(.sleepStatus) }
            #expect(store.sleepMode == .off && !store.sleepControl.needsRelease)
            #expect(store.sleepControl.message == nil && store.sleepActionError == nil)
            #expect(store.sleepControl.displayMessage(english: true) == nil)
            service.statusError = nil
            try await waitUntil(seconds: 8) { store.sleepControl.status != nil }
            #expect(store.sleepControl.message == nil && store.sleepMode == .off)
            #expect(service.operations.allSatisfy { $0 == .sleepStatus } && idle.events.isEmpty)
        }
    }

    @Test func startupStillReportsUnfinishedRecovery() async throws {
        let service = FakeSleepService()
        service.recoveryPending = true
        let controller = SleepInhibitionController(helper: service, lights: FakeSleepLights())
        controller.start()
        defer { controller.stop() }
        try await waitUntil { controller.phase == .unknown }
        #expect(controller.needsRelease && controller.message != nil)
        let checks = service.operations.count
        service.statusError = .timeout
        try await waitUntil { service.operations.count > checks }
        #expect(controller.message != nil && controller.needsRelease)
        #expect(service.operations.allSatisfy { $0 == .sleepStatus })
    }

    @Test func absentFreshStatusDoesNotDisableOrReconnectSleepSession() async throws {
        let service = FakeSleepService(), lights = FakeSleepLights()
        let controller = SleepInhibitionController(helper: service, lights: lights)
        try await controller.setEnabled(true)
        service.unavailableHeartbeats = .max
        controller.start()
        defer { controller.stop() }
        try await waitUntil { service.heartbeats >= 1 }
        #expect(service.active && !service.operations.contains(.sleepDisable))
        #expect(controller.message?.contains("等待服务响应") == true)
        #expect(controller.displayMessage(english: true)?.contains("Waiting for the service") == true)
        service.unavailableHeartbeats = 0
        try await waitUntil { controller.message == nil && service.heartbeats >= 2 }
        #expect(controller.message == nil && controller.phase == .on)
        #expect(service.operations.filter { $0 == .sleepEnable }.count == 1 && !service.operations.contains(.sleepDisable))
    }

    private func waitUntil(seconds: Int = 2, _ condition: () -> Bool) async throws {
        for _ in 0..<(seconds * 50) {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(condition())
    }

    @Test func exportIncludesPersistedAppEventsAndHelperFailureDetails() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = SleepDiagnosticLog(url: directory.appendingPathComponent("sleep.log"))
        let service = FakeSleepService(), lights = FakeSleepLights()
        let controller = SleepInhibitionController(helper: service, lights: lights, diagnostics: log)
        try await controller.setEnabled(true)
        try await controller.setEnabled(false)
        let report = await controller.diagnosticDetails()
        #expect(report.contains("phase=off") && report.contains("toggle.requested"))
        #expect(report.contains("toggle.confirmed") && report.contains("restore.failed code=42"))
        #expect(service.operations.contains(.sleepDiagnostics))
    }

    @Test func unavailableLightsNeverChangeSystemPower() async throws {
        let service = FakeSleepService(), lights = FakeSleepLights()
        lights.failPreparation = true
        let controller = SleepInhibitionController(helper: service, lights: lights)
        await #expect(throws: SleepLightingError.self) { try await controller.setEnabled(true) }
        #expect(!service.active && service.operations.isEmpty)
        #expect(controller.phase == .off && controller.message != nil)
        let failure = controller.message
        controller.start()
        defer { controller.stop() }
        try await waitUntil { controller.status != nil }
        #expect(controller.message == failure)
    }

    @Test func uncertainEnableIsCompensatedWithoutAutomaticallyReenabling() async throws {
        let service = FakeSleepService(), lights = FakeSleepLights()
        service.failAfterEnable = true
        let controller = SleepInhibitionController(helper: service, lights: lights)
        await #expect(throws: HelperClientError.self) { try await controller.setEnabled(true) }
        #expect(!service.active && controller.phase == .off)
        #expect(service.operations == [.sleepEnable, .sleepDisable])
    }

    @Test func failedRestoreRemainsUnknownUntilExplicitRetry() async throws {
        let service = FakeSleepService(), lights = FakeSleepLights()
        let controller = SleepInhibitionController(helper: service, lights: lights)
        try await controller.setEnabled(true)
        service.failDisable = true
        await #expect(throws: HelperClientError.self) { try await controller.release() }
        #expect(controller.phase == .unknown && controller.needsRelease && service.active)
        service.failDisable = false
        try await controller.release()
        #expect(controller.phase == .off && !service.active)
    }

    @Test func lightingFailureReleasesSystemOverride() async throws {
        let service = FakeSleepService(), lights = FakeSleepLights()
        let controller = SleepInhibitionController(helper: service, lights: lights)
        try await controller.setEnabled(true)
        lights.failure?("test lighting failure")
        try await waitUntil { !service.active && controller.message != nil }
        #expect(controller.phase == .off)
    }

    @Test func backgroundAutomaticFanModeStillRenewsSleepLeaseAndQuitReleasesIt() async throws {
        let service = FakeSleepService(), lights = FakeSleepLights()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "SleepControllerTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let store = AppStore(defaults: defaults, storageDirectory: directory, reader: EmptyHardware(), helper: service, sleepLights: lights)
        defer {
            store.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        store.settings.menuDisplay = .none
        store.setDetailedMonitoring(false)
        store.start()
        try await waitUntil { service.operations.contains(.sleepStatus) }
        try await store.sleepControl.setEnabled(true)
        try await waitUntil { service.heartbeats > 0 }
        #expect(!store.hasCustomControl && service.active && store.canRegisterHelper)
        store.settings = AppSettings()
        #expect(store.sleepControl.isOn)
        try await store.restoreForTermination()
        #expect(!service.active && !store.sleepControl.needsRelease)
        #expect(!service.operations.contains(.restore))
    }

    @Test func anotherClientsLeaseIsDisplayedWithoutClaimingOrReleasingIt() async throws {
        let service = FakeSleepService(), lights = FakeSleepLights()
        service.active = true; service.ownedByAnotherClient = true
        let controller = SleepInhibitionController(helper: service, lights: lights)
        await #expect(throws: SleepInhibitionError.self) { try await controller.setEnabled(true) }
        controller.start()
        defer { controller.stop() }
        try await waitUntil { controller.phase == .off }
        #expect(service.active && !controller.isOn)
        #expect(controller.message != nil)
    }

    @Test func disconnectReacquiresLeaseAfterConfirmedRecovery() async throws {
        let service = FakeSleepService(), lights = FakeSleepLights()
        let controller = SleepInhibitionController(helper: service, lights: lights)
        service.onDisconnect = { controller.disconnected() }
        try await controller.setEnabled(true)
        service.disconnect()
        #expect(controller.phase == .unknown)
        controller.start()
        defer { controller.stop() }
        try await waitUntil { controller.phase == .on && service.operations.filter { $0 == .sleepEnable }.count == 2 }
        #expect(service.active && lights.failure != nil)
    }

    @Test func safetyRecoveryNeverReacquiresLease() async throws {
        let service = FakeSleepService(), lights = FakeSleepLights()
        let controller = SleepInhibitionController(helper: service, lights: lights)
        service.onDisconnect = { controller.disconnected() }
        try await controller.setEnabled(true)
        service.disconnect()
        service.recoveryReason = .safety
        controller.start()
        defer { controller.stop() }
        try await waitUntil { controller.phase == .off }
        #expect(!service.active && service.operations.filter { $0 == .sleepEnable }.count == 1)
    }

    @Test func serviceRestartDoesNotRetryAnUnknownPriorSafetyFailure() async throws {
        let service = FakeSleepService(), lights = FakeSleepLights()
        let controller = SleepInhibitionController(helper: service, lights: lights)
        service.onDisconnect = { controller.disconnected() }
        try await controller.setEnabled(true)
        service.disconnect()
        service.recoveryReason = .serviceRestarted
        controller.start()
        defer { controller.stop() }
        try await waitUntil { controller.phase == .off }
        #expect(!service.active && service.operations.filter { $0 == .sleepEnable }.count == 1)
    }

    @Test func expiredLeaseResumesWhenConnectionRemainsOpen() async throws {
        let service = FakeSleepService(), lights = FakeSleepLights()
        let controller = SleepInhibitionController(helper: service, lights: lights)
        controller.start()
        defer { controller.stop() }
        try await controller.setEnabled(true)
        try await waitUntil { service.heartbeats > 0 }
        service.active = false
        service.recoveryReason = .heartbeatExpired
        try await waitUntil { service.operations.filter { $0 == .sleepEnable }.count == 2 && controller.phase == .on }
        #expect(service.active)
    }

    @Test func userDisableDuringAutomaticReenableWins() async throws {
        let service = FakeSleepService(), lights = FakeSleepLights()
        let controller = SleepInhibitionController(helper: service, lights: lights)
        service.onDisconnect = { controller.disconnected() }
        try await controller.setEnabled(true)
        service.disconnect()
        service.holdEnable = true
        controller.start()
        defer { controller.stop() }
        try await waitUntil { service.enableContinuation != nil }
        let disable = Task { try await controller.setEnabled(false) }
        await Task.yield()
        service.enableContinuation?.resume(); service.enableContinuation = nil
        try await disable.value
        #expect(!service.active && controller.phase == .off)
    }

    @Test func fanDisconnectDoesNotEndIndependentSleepLease() async throws {
        let fanService = FakeSleepService(), sleepService = FakeSleepService(), lights = FakeSleepLights()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "SleepControllerTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let store = AppStore(defaults: defaults, storageDirectory: directory, reader: EmptyHardware(),
                             helper: fanService, sleepLights: lights, sleepHelper: sleepService)
        defer {
            store.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        store.start()
        try await store.sleepControl.setEnabled(true)
        fanService.disconnect()
        try await waitUntil { sleepService.heartbeats > 0 }
        #expect(sleepService.active && store.sleepControl.phase == .on && lights.failure != nil)
        sleepService.disconnect()
        #expect(store.sleepControl.phase == .unknown)
        try await waitUntil { store.sleepControl.phase == .on && sleepService.operations.filter { $0 == .sleepEnable }.count == 2 }
        #expect(sleepService.active)
    }
}
